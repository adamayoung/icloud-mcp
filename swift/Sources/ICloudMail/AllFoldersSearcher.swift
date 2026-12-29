import Foundation
import ICloudCore

/// Paths compare the way the TypeScript server's `localeCompare` does, so both list folders alike.
func pathPrecedes(_ a: String, _ b: String) -> Bool {
    a.compare(b, locale: Locale(identifier: "en")) == .orderedAscending
}

/// Searches every folder in scope and merges the matches newest first by received date. iCloud has
/// no cross-folder search, so each folder is opened and searched on its own; up to
/// `maxConnections` connections take folders from a shared queue in parallel.
///
/// Pass 1 opens each folder read-only, runs SEARCH and fetches only UID and INTERNALDATE for the
/// matches. Pass 2 fetches full summaries for just the requested page.
struct AllFoldersSearcher<Client: IMAPReadClient>: Sendable {
    /// The caller's own connection. It is not logged out here.
    let primary: MailReader<Client>
    /// Opens another connection with the same credentials. Ones that fail to open are ignored:
    /// the search carries on with fewer.
    var openExtra: (@Sendable () async throws -> MailReader<Client>)?
    var maxConnections = AllFoldersSearch.maxConnections
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }

    /// Give up on a connection after this many folders fail in a row: it is likely gone.
    static var maxConsecutiveFailures: Int { 3 }
    /// Only open another connection for every this many folders still to search.
    static var foldersPerExtraConnection: Int { 8 }

    struct Hit: Sendable {
        var folder: String
        var uid: UInt32
        var received: Date
    }

    final class Worker: Sendable {
        let reader: MailReader<Client>
        init(_ reader: MailReader<Client>) { self.reader = reader }
    }

    /// Everything the connections share while they search.
    actor Progress {
        var queue: [MailFolder]
        var hits: [Hit] = []
        var failedFolders: [String] = []
        var cappedFolders: [AllFoldersSearchResult.CappedFolder] = []
        var notSearched: [MailFolder] = []
        var foldersSearched = 0
        var totalMatches = 0
        var fatal: (any Error)?
        var lastFailure: (any Error)?
        var workers: [(worker: Worker, consecutiveFailures: Int, retired: Bool)] = []
        private var active = 0
        private var idleWaiters: [CheckedContinuation<Void, Never>] = []

        init(queue: [MailFolder]) { self.queue = queue }

        /// Registers a connection as searching, unless there is nothing left for it to do.
        func begin(_ worker: Worker, onlyIfWork: Bool) -> Bool {
            if onlyIfWork, queue.isEmpty || fatal != nil { return false }
            workers.append((worker, 0, false))
            active += 1
            return true
        }

        func end() {
            active -= 1
            if active == 0 {
                idleWaiters.forEach { $0.resume() }
                idleWaiters = []
            }
        }

        func waitUntilIdle() async {
            if active == 0 { return }
            await withCheckedContinuation { idleWaiters.append($0) }
        }

        /// The next folder for this connection, or nil when it should stop.
        func next(for worker: Worker, outOfTime: Bool) -> MailFolder? {
            guard fatal == nil, let index = workers.firstIndex(where: { $0.worker === worker }),
                !workers[index].retired, !queue.isEmpty
            else { return nil }
            if outOfTime {
                notSearched += queue
                queue = []
                return nil
            }
            return queue.removeFirst()
        }

        func found(_ folder: String, matches: Int, dated: [Hit], by worker: Worker) {
            foldersSearched += 1
            totalMatches += matches
            hits += dated
            if matches > dated.count { cappedFolders.append(.init(folder: folder, matches: matches)) }
            if let index = workers.firstIndex(where: { $0.worker === worker }) {
                workers[index].consecutiveFailures = 0
            }
        }

        func failed(_ folder: String, error: any Error, by worker: Worker) {
            failedFolders.append(folder)
            lastFailure = error
            guard let index = workers.firstIndex(where: { $0.worker === worker }) else { return }
            workers[index].consecutiveFailures += 1
            // Several failures in a row: this connection is likely gone. Leave the rest to others.
            if workers[index].consecutiveFailures >= AllFoldersSearcher.maxConsecutiveFailures {
                workers[index].retired = true
            }
        }

        func stop(_ error: any Error) { if fatal == nil { fatal = error } }

        /// Called once everything has stopped: what is left was never reached.
        func finish() throws {
            notSearched += queue
            queue = []
            if let fatal { throw fatal }
            // Every connection gave up without searching anything: say why, not "no results".
            if foldersSearched == 0, let lastFailure, workers.allSatisfy(\.retired) { throw lastFailure }
        }

        var hasWork: Bool { !queue.isEmpty && fatal == nil }
        /// Healthiest first, so a short page does not start on a connection that just failed.
        var readersForPage: [MailReader<Client>] {
            workers.sorted { $0.consecutiveFailures < $1.consecutiveFailures }.map(\.worker.reader)
        }
    }

    func search(_ criteria: AllFoldersSearch) async throws -> AllFoldersSearchResult {
        let started = now()
        let all = try await primary.folders()
        let (scope, unknownFolders) = Self.selectFolders(all, criteria)

        var skippedEmpty = 0
        var queue: [MailFolder] = []
        for folder in scope {
            if Self.couldNotMatch(folder, criteria) { skippedEmpty += 1 } else { queue.append(folder) }
        }
        let query = IMAPSearchQuery(
            since: criteria.since, before: criteria.before, from: criteria.from, to: criteria.to,
            subject: criteria.subject, text: criteria.text, unseen: criteria.unreadOnly,
            flagged: criteria.flaggedOnly)
        let progress = Progress(queue: queue)

        // Extra connections start opening at once, and are logged out however the search ends.
        let openings = extraConnections(for: queue.count).map { open in
            Task<MailReader<Client>?, Never> { try? await open() }
        }
        let helpers = openings.map { opening in
            Task {
                guard let reader = await opening.value else { return }
                await run(Worker(reader), progress, query, criteria, started, onlyIfWork: true)
            }
        }
        defer {
            // Ones still connecting are closed when they finish, without holding up the result.
            for opening in openings {
                Task { await opening.value?.client.logout() }
            }
        }

        let (page, messages): ([Hit], [FolderMessage]) = try await withTaskCancellationHandler {
            await run(Worker(primary), progress, query, criteria, started, onlyIfWork: false)
            await progress.waitUntilIdle()
            // Only wait for connections still being opened if there is work left for them (every
            // connection so far gave up). Otherwise a slow connect would hold up the result.
            if await progress.hasWork {
                for helper in helpers { await helper.value }
            }
            try await progress.finish()
            let hits = await progress.hits.sorted { a, b in
                if a.received != b.received { return a.received > b.received }
                if a.folder != b.folder { return pathPrecedes(a.folder, b.folder) }
                return a.uid > b.uid
            }
            let page = Array(hits.dropFirst(criteria.offset).prefix(criteria.limit))
            return (page, try await fetchPage(page, readers: await progress.readersForPage))
        } onCancel: {
            (openings.map { $0.cancel } + helpers.map { $0.cancel }).forEach { $0() }
        }

        let notSearched = await progress.notSearched
        let failed = await progress.failedFolders
        let capped = await progress.cappedFolders
        let hitCount = await progress.hits.count
        let end = criteria.offset + page.count
        let complete = notSearched.isEmpty && failed.isEmpty && capped.isEmpty
        let order = Dictionary(scope.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { a, _ in a })
        let position: (String) -> Int = { order[$0] ?? 0 }
        return AllFoldersSearchResult(
            total: await progress.totalMatches, offset: criteria.offset, limit: criteria.limit,
            nextOffset: end < hitCount ? end : nil, messages: messages, complete: complete,
            foldersSearched: await progress.foldersSearched, foldersSkippedEmpty: skippedEmpty,
            foldersNotSearched: Self.summarize(notSearched),
            failedFolders: failed.sorted { position($0) < position($1) }, unknownFolders: unknownFolders,
            cappedFolders: capped.sorted { position($0.folder) < position($1.folder) },
            connections: await progress.workers.count, elapsed: now() - started,
            note: complete
                ? nil
                : Self.note(
                    notSearched: notSearched.count, failed: failed, capped: capped, advice: primary.advice))
    }

    /// One connection taking folders from the queue until there are none, time runs out, or it fails.
    private func run(
        _ worker: Worker, _ progress: Progress, _ query: IMAPSearchQuery, _ criteria: AllFoldersSearch,
        _ started: ContinuousClock.Instant, onlyIfWork: Bool
    ) async {
        guard await progress.begin(worker, onlyIfWork: onlyIfWork) else { return }
        while let folder = await progress.next(for: worker, outOfTime: now() - started >= criteria.timeBudget)
        {
            do {
                let reader = worker.reader
                try await reader.examine(folder.path)
                let uids = try await reader.searchUIDs(query).sorted(by: >)
                let kept = Array(uids.prefix(AllFoldersSearch.maxMatchesPerFolder))
                var dated: [Hit] = []
                if !kept.isEmpty {
                    dated = try await reader.fetch(kept, .internalDate).map {
                        Hit(
                            folder: folder.path, uid: $0.uid,
                            received: $0.internalDate ?? Date(timeIntervalSince1970: 0))
                    }
                }
                await progress.found(folder.path, matches: uids.count, dated: dated, by: worker)
            } catch IMAPFailure.authenticationRejected {
                await progress.stop(IMAPFailure.authenticationRejected)
            } catch {
                await progress.failed(folder.path, error: error, by: worker)
            }
        }
        await progress.end()
    }

    private func extraConnections(for folders: Int) -> [@Sendable () async throws -> MailReader<Client>] {
        guard let openExtra else { return [] }
        let count = min(max(1, maxConnections) - 1, (folders - 1) / Self.foldersPerExtraConnection)
        return Array(repeating: openExtra, count: max(0, count))
    }

    /// The page's summaries, folders spread over every connection that works, keeping the merged
    /// order. Opening a folder is the slow part, and a page can span as many folders as it has
    /// messages. A connection that fails hands its folder back for the others and is not used again.
    private func fetchPage(_ page: [Hit], readers: [MailReader<Client>]) async throws -> [FolderMessage] {
        guard !page.isEmpty else { return [] }
        var byFolder: [(folder: String, uids: [UInt32])] = []
        for hit in page {
            if let index = byFolder.firstIndex(where: { $0.folder == hit.folder }) {
                byFolder[index].uids.append(hit.uid)
            } else {
                byFolder.append((hit.folder, [hit.uid]))
            }
        }
        let work = PageWork(pending: byFolder)
        var readers = readers
        // Usually one round. Another is needed when a connection fails after the others ran out of work.
        while await work.hasPending {
            guard !readers.isEmpty else {
                throw await work.failure ?? IMAPFailure.noAnswer(code: "NO_CONNECTION")
            }
            readers = try await withThrowingTaskGroup(of: MailReader<Client>?.self) { group in
                for reader in readers {
                    group.addTask {
                        while let next = await work.take() {
                            do {
                                try await reader.examine(next.folder)
                                let fetched = try await reader.fetch(next.uids, .summary)
                                await work.done(next.folder, fetched.map(MailReader<Client>.summary))
                            } catch IMAPFailure.authenticationRejected {
                                throw IMAPFailure.authenticationRejected
                            } catch {
                                await work.handBack(next, error: error)
                                return nil
                            }
                        }
                        return reader
                    }
                }
                var working: [MailReader<Client>] = []
                for try await reader in group {
                    if let reader { working.append(reader) }
                }
                return working
            }
        }
        let summaries = await work.summaries
        // A message deleted between the two passes just drops out of the page.
        return page.compactMap { hit in
            summaries[PageWork.Key(folder: hit.folder, uid: hit.uid)].map {
                FolderMessage(folder: hit.folder, summary: $0)
            }
        }
    }

    private actor PageWork {
        struct Key: Hashable {
            var folder: String
            var uid: UInt32
        }

        var pending: [(folder: String, uids: [UInt32])]
        var summaries: [Key: MessageSummary] = [:]
        var failure: (any Error)?

        init(pending: [(folder: String, uids: [UInt32])]) { self.pending = pending }

        var hasPending: Bool { !pending.isEmpty }
        func take() -> (folder: String, uids: [UInt32])? { pending.isEmpty ? nil : pending.removeFirst() }
        func done(_ folder: String, _ fetched: [MessageSummary]) {
            for summary in fetched { summaries[Key(folder: folder, uid: summary.uid)] = summary }
        }
        func handBack(_ work: (folder: String, uids: [UInt32]), error: any Error) {
            failure = error
            pending.append(work)
        }
    }

    // MARK: Scope

    /// Folders skipped unless named in `folders` or `includeTrashAndJunk` is set.
    private static var noisySpecialUse: Set<String> { ["\\trash", "\\junk"] }

    /// Which folders to search, Inbox first and then by size.
    static func selectFolders(_ all: [MailFolder], _ criteria: AllFoldersSearch) -> (
        scope: [MailFolder], unknownFolders: [String]
    ) {
        var scope: [MailFolder] = []
        var unknown: [String] = []
        if let named = criteria.folders, !named.isEmpty {
            var seen = Set<String>()
            var chosen = Set<String>()
            for path in named where seen.insert(path).inserted {
                let found = all.filter { isAtOrUnder($0, path) }
                if !found.contains(where: \.selectable) { unknown.append(path) }
                for folder in found where folder.selectable && chosen.insert(folder.path).inserted {
                    scope.append(folder)
                }
            }
        } else {
            scope = all.filter {
                $0.selectable
                    && (criteria.includeTrashAndJunk
                        || !noisySpecialUse.contains(($0.specialUse ?? "").lowercased()))
            }
        }
        scope.removeAll { folder in criteria.excludeFolders.contains { isAtOrUnder(folder, $0) } }
        scope.sort { a, b in
            if priority(a) != priority(b) { return priority(a) < priority(b) }
            if (a.messages ?? 0) != (b.messages ?? 0) { return (a.messages ?? 0) > (b.messages ?? 0) }
            return pathPrecedes(a.path, b.path)
        }
        return (scope, unknown.sorted())
    }

    /// Search order, so that running out of time loses the least likely folders: Inbox, Sent and
    /// Archive first, then the rest largest first. Large folders going early also keeps one big
    /// folder from finishing last on its own connection.
    private static func priority(_ folder: MailFolder) -> Int {
        if folder.path.uppercased() == "INBOX" { return 0 }
        switch (folder.specialUse ?? "").lowercased() {
        case "\\sent": return 1
        case "\\archive": return 2
        default: return 3
        }
    }

    private static func isAtOrUnder(_ folder: MailFolder, _ path: String) -> Bool {
        folder.path == path || (!folder.delimiter.isEmpty && folder.path.hasPrefix(path + folder.delimiter))
    }

    /// Counts that rule a folder out without opening it.
    private static func couldNotMatch(_ folder: MailFolder, _ criteria: AllFoldersSearch) -> Bool {
        folder.messages == 0 || (criteria.unreadOnly && folder.unseen == 0)
    }

    /// Folders not reached, counted by their top-level folder, biggest group first.
    private static func summarize(_ folders: [MailFolder]) -> AllFoldersSearchResult.NotSearched {
        var groups: [String: Int] = [:]
        for folder in folders {
            let top =
                folder.delimiter.isEmpty
                ? folder.path
                : folder.path.components(separatedBy: folder.delimiter).first ?? folder.path
            groups[top, default: 0] += 1
        }
        return .init(
            count: folders.count,
            topLevel: groups.map { .init(folder: $0.key, count: $0.value) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : pathPrecedes($0.folder, $1.folder) })
    }

    private static func note(
        notSearched: Int, failed: [String], capped: [AllFoldersSearchResult.CappedFolder],
        advice: MailAdvice
    ) -> String {
        var parts: [String] = []
        if notSearched > 0 {
            parts.append(
                "Ran out of time with \(notSearched) folder(s) not searched (grouped by top-level folder in "
                    + "foldersNotSearched). Search those with `folders` (a top-level folder includes its "
                    + "subfolders), raise timeBudgetSeconds, or narrow the filters.")
        }
        if !failed.isEmpty { parts.append("\(failed.count) folder(s) could not be searched.") }
        if !capped.isEmpty {
            parts.append(
                "Some folders had more than \(AllFoldersSearch.maxMatchesPerFolder) matches; only their newest "
                    + "are included. \(advice.searchOneFolder)")
        }
        return parts.joined(separator: " ")
    }
}
