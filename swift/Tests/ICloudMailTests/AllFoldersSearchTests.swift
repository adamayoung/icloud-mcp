import Foundation
import ICloudCore
import Synchronization
import Testing

@testable import ICloudMail

// The cases of the TypeScript server's test/mail/searchAll.test.ts, on the Swift searcher.
// `toSequenceSet` has no twin: swift-nio-imap builds the UID sets.

private typealias Searcher = AllFoldersSearcher<FakeIMAP>

private func folder(_ path: String, specialUse: String? = nil, selectable: Bool = true, messages: Int = 1)
    -> MailFolder
{
    MailFolder(
        path: path, name: path, delimiter: "/", specialUse: specialUse, subscribed: true,
        selectable: selectable,
        messages: messages, unseen: 0)
}

/// Message `uid`, received on 2026-11-`day`.
private func on(_ uid: UInt32, _ day: Int, seen: Bool = true) -> FakeIMAP.Stored {
    var message = IMAPMessage(uid: uid)
    message.envelope.subject = "Message \(uid)"
    message.flags = seen ? ["\\Seen"] : []
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    message.internalDate = calendar.date(from: DateComponents(year: 2026, month: 11, day: day))
    return FakeIMAP.Stored(message: message)
}

private func state(_ boxes: [(path: String, specialUse: String?, mail: [FakeIMAP.Stored])]) -> FakeIMAP.State
{
    var state = FakeIMAP.State()
    for box in boxes {
        state.folders.append(IMAPFolder(path: box.path, delimiter: "/", specialUse: box.specialUse))
        state.mail[box.path] = box.mail
    }
    return state
}

private func criteria(
    from: String? = nil, unreadOnly: Bool = false, limit: Int = 25, offset: Int = 0, folders: [String]? = nil,
    excludeFolders: [String] = [], includeTrashAndJunk: Bool = false, timeBudget: Duration = .seconds(25)
) -> AllFoldersSearch {
    AllFoldersSearch(
        from: from, unreadOnly: unreadOnly, limit: limit, offset: offset, folders: folders,
        excludeFolders: excludeFolders, includeTrashAndJunk: includeTrashAndJunk, timeBudget: timeBudget)
}

/// Counts the extra connections asked for.
private final class Counter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func next() -> Int {
        count.withLock { count in
            count += 1
            return count - 1
        }
    }
}

private func reader(_ fake: FakeIMAP) -> MailReader<FakeIMAP> { MailReader(client: fake, text: .marking) }

/// A clock the test moves by hand.
private final class HandClock: Sendable {
    private let start = ContinuousClock.now
    private let passed = Mutex(Duration.zero)
    func advance(_ by: Duration) { passed.withLock { $0 += by } }
    var now: @Sendable () -> ContinuousClock.Instant { { self.start + self.passed.withLock { $0 } } }
}

extension FakeIMAP {
    fileprivate var examined: [String] {
        calls.filter { $0.hasPrefix("EXAMINE ") }.map { String($0.dropFirst("EXAMINE ".count)) }
    }
    fileprivate var onlyRead: Bool { !calls.contains { $0.hasPrefix("SELECT") || $0.hasPrefix("STORE") } }
    fileprivate var summaryFetches: Int { state.withLock { $0.fetches.filter(\.summaries).count } }

    /// Makes every search and fetch wait a moment, so connections really interleave.
    fileprivate func slow() -> FakeIMAP {
        state.withLock { state in
            state.onSearch = { _, _ in
                try await Task.sleep(for: .milliseconds(1))
                return nil
            }
            state.onFetch = { _ in try await Task.sleep(for: .milliseconds(1)) }
        }
        return self
    }

    fileprivate func failEverySearch(_ failure: IMAPFailure) {
        state.withLock { $0.onSearch = { _, _ in throw failure } }
    }

    fileprivate func waitForLogout() async throws {
        for _ in 0..<500 where !calls.contains("LOGOUT") { try await Task.sleep(for: .milliseconds(5)) }
    }
}

@Suite struct SelectFoldersTests {
    private static let all = [
        folder("Archive"), folder("Deleted Messages", specialUse: "\\Trash"),
        folder("Junk", specialUse: "\\Junk"),
        folder("INBOX", specialUse: "\\Inbox"), folder("Projects", selectable: false),
        folder("Projects/Alpha"),
        folder("Projects/Beta"), folder("Projects Old"),
    ]

    @Test func searchesTheInboxFirstAndSkipsTrashJunkAndUnselectableFoldersByDefault() {
        let (scope, _) = Searcher.selectFolders(Self.all, criteria())
        #expect(scope.map(\.path) == ["INBOX", "Archive", "Projects Old", "Projects/Alpha", "Projects/Beta"])
    }

    @Test func includesTrashAndJunkOnRequest() {
        let (scope, _) = Searcher.selectFolders(Self.all, criteria(includeTrashAndJunk: true))
        #expect(scope.map(\.path).contains("Deleted Messages"))
        #expect(scope.map(\.path).contains("Junk"))
    }

    @Test func excludesFoldersAndTheirSubfoldersNotSiblingsSharingAPrefix() {
        let (scope, _) = Searcher.selectFolders(
            Self.all, criteria(excludeFolders: ["Projects", "Archive"]))
        #expect(scope.map(\.path) == ["INBOX", "Projects Old"])
    }

    @Test func limitsToNamedFoldersAndTheirSubfoldersAllowsTrashAndReportsUnknownOnes() {
        let (scope, unknown) = Searcher.selectFolders(
            Self.all,
            criteria(folders: [
                "Deleted Messages", "Nope", "Projects", "INBOX", "INBOX", "Projects/Beta",
            ]))
        #expect(scope.map(\.path) == ["INBOX", "Deleted Messages", "Projects/Alpha", "Projects/Beta"])
        #expect(unknown == ["Nope"])
    }

    @Test func ordersInboxSentAndArchiveFirstThenTheLargestFolders() {
        let (scope, _) = Searcher.selectFolders(
            [
                folder("A small", messages: 3), folder("Sent Messages", specialUse: "\\Sent", messages: 1),
                folder("Z big", messages: 900), folder("Archive", specialUse: "\\Archive", messages: 2),
                folder("INBOX", specialUse: "\\Inbox", messages: 1), folder("M medium", messages: 50),
                folder("B small", messages: 3),
            ], criteria())
        #expect(
            scope.map(\.path) == [
                "INBOX", "Sent Messages", "Archive", "Z big", "M medium", "A small", "B small",
            ])
    }
}

@Suite struct AllFoldersSearchOnOneConnectionTests {
    private func setup() -> FakeIMAP {
        var state = state([
            ("INBOX", "\\Inbox", [on(1, 1), on(2, 5), on(3, 9)]),
            ("Archive", "\\Archive", [on(10, 2), on(11, 7)]),
            ("Empty", nil, []), ("Trash", "\\Trash", [on(50, 20)]), ("Old/2019", nil, [on(4, 3)]),
        ])
        state.searchResults = ["INBOX": [1, 3], "Old/2019": []]
        return FakeIMAP(state)
    }

    @Test func mergesMatchesFromEveryFolderNewestFirstOpeningEachReadOnly() async throws {
        let fake = setup()
        let result = try await Searcher(primary: reader(fake)).search(criteria(from: "alice"))
        #expect(fake.state.withLock { $0.searches.allSatisfy { $0 == IMAPSearchQuery(from: "alice") } })
        #expect(result.messages.map(\.folder) == ["INBOX", "Archive", "Archive", "INBOX"])
        #expect(result.messages.map(\.summary.uid) == [3, 11, 10, 1])
        #expect(result.messages[0].summary.subject == "Message 3")
        #expect(result.total == 4)
        #expect(result.nextOffset == nil)
        #expect(result.complete)
        #expect(result.foldersSearched == 3)
        #expect(result.foldersSkippedEmpty == 1)
        #expect(result.foldersNotSearched == .init(count: 0, topLevel: []))
        #expect(result.failedFolders.isEmpty)
        #expect(result.cappedFolders.isEmpty)
        #expect(result.note == nil)
        #expect(fake.onlyRead)
        #expect(!fake.examined.contains("Trash"))
        #expect(!fake.examined.contains("Empty"))
    }

    @Test func pagesAcrossFolders() async throws {
        let first = try await Searcher(primary: reader(setup())).search(criteria(limit: 3))
        #expect(first.messages.map(\.summary.uid) == [3, 11, 10])
        #expect(first.nextOffset == 3)
        let second = try await Searcher(primary: reader(setup())).search(
            criteria(limit: 3, offset: 3))
        #expect(second.messages.map(\.summary.uid) == [1])
        #expect(second.nextOffset == nil)
    }

    @Test func skipsFoldersWithNothingUnreadWhenOnlyUnreadMailIsWanted() async throws {
        let fake = FakeIMAP(state([("INBOX", nil, [on(1, 1, seen: false)]), ("Read", nil, [on(2, 2)])]))
        let result = try await Searcher(primary: reader(fake)).search(criteria(unreadOnly: true))
        #expect(Set(fake.examined) == ["INBOX"])
        #expect(result.foldersSearched == 1)
        #expect(result.foldersSkippedEmpty == 1)
    }

    @Test func stopsAtTheTimeBudgetAndReturnsPartialResultsWithANote() async throws {
        let fake = setup()
        let clock = HandClock()
        fake.state.withLock { state in
            state.onSearch = { _, _ in
                clock.advance(.seconds(10))
                return [1, 3]
            }
        }
        var searcher = Searcher(primary: reader(fake))
        searcher.now = clock.now
        let result = try await searcher.search(criteria(timeBudget: .seconds(15)))
        #expect(result.foldersSearched == 2)
        #expect(result.foldersNotSearched == .init(count: 1, topLevel: [.init(folder: "Old", count: 1)]))
        #expect(!result.complete)
        #expect(result.note?.contains("1 folder(s) not searched") == true)
        #expect(!result.messages.isEmpty)
    }

    @Test func keepsGoingWhenOneFolderFails() async throws {
        let fake = setup()
        fake.state.withLock { state in
            state.onSearch = { call, _ in
                if call == 1 { throw IMAPFailure.noAnswer(code: "BAD") }
                return nil
            }
        }
        let result = try await Searcher(primary: reader(fake)).search(criteria())
        #expect(result.failedFolders == ["INBOX"])
        #expect(!result.complete)
        #expect(result.messages.map(\.folder) == ["Archive", "Archive"])
    }

    @Test func listsAFolderWhoseSearchICloudRefusedAsFailedNotAsSearched() async throws {
        let fake = setup()
        fake.state.withLock { state in
            state.onSearch = { call, _ in
                if call == 1 { throw IMAPFailure.refused(code: "NO") }
                return nil
            }
        }
        let result = try await Searcher(primary: reader(fake)).search(criteria())
        #expect(result.failedFolders == ["INBOX"])
        #expect(result.foldersSearched == 2)
        #expect(!result.complete)
    }

    @Test func givesUpAfterRepeatedFailuresAndRethrowsAuthFailuresAtOnce() async throws {
        let dead = setup()
        dead.failEverySearch(.noAnswer(code: "CONNECTION_CLOSED"))
        await #expect(throws: IMAPFailure.noAnswer(code: "CONNECTION_CLOSED")) {
            try await Searcher(primary: reader(dead)).search(criteria())
        }

        let rejected = setup()
        rejected.state.withLock { state in
            state.onSearch = { call, _ in
                if call == 1 { throw IMAPFailure.authenticationRejected }
                return nil
            }
        }
        await #expect(throws: IMAPFailure.authenticationRejected) {
            try await Searcher(primary: reader(rejected)).search(criteria())
        }
        // It stopped there: no other folder was tried.
        #expect(rejected.state.withLock { $0.searches.count } == 1)
    }

    @Test func capsVeryLargeFoldersToTheirNewestMatchesAndSaysSo() async throws {
        let cap = AllFoldersSearch.maxMatchesPerFolder
        let fake = FakeIMAP(state([("Big", nil, (1...UInt32(cap + 5)).map { on($0, 1) })]))
        let result = try await Searcher(primary: reader(fake)).search(criteria(limit: 1))
        #expect(result.total == cap + 5)
        #expect(result.cappedFolders == [.init(folder: "Big", matches: cap + 5)])
        #expect(!result.complete)
        #expect(result.note?.contains("more than 500 matches") == true)
        // Dates were read for the newest matches only.
        let dated = fake.state.withLock { $0.fetches.first { !$0.summaries }?.uids ?? [] }
        #expect(dated.count == cap)
        #expect(dated.min() == 6)
        #expect(dated.max() == UInt32(cap + 5))
    }

    @Test func groupsFoldersNotReachedByTopLevelFolder() async throws {
        let fake = FakeIMAP(
            state([
                ("INBOX", nil, (1...9).map { on($0, 1) }), ("Work/A", nil, (1...3).map { on($0, 1) }),
                ("Work/B", nil, (1...2).map { on($0, 1) }), ("Receipts", nil, [on(4, 1)]),
            ]))
        let clock = HandClock()
        fake.state.withLock { state in
            state.onSearch = { _, _ in
                clock.advance(.seconds(30))
                return []
            }
        }
        var searcher = Searcher(primary: reader(fake))
        searcher.now = clock.now
        let result = try await searcher.search(criteria(timeBudget: .seconds(25)))
        #expect(result.foldersSearched == 1)
        #expect(
            result.foldersNotSearched
                == .init(
                    count: 3,
                    topLevel: [.init(folder: "Work", count: 2), .init(folder: "Receipts", count: 1)]))
    }
}

@Suite struct AllFoldersSearchInParallelTests {
    /// `count` folders under Work, one message each.
    private func many(_ count: Int) -> FakeIMAP.State {
        state(
            (1...count).map { index in
                (String(format: "Work/F%02d", index), nil, [on(UInt32(index), index % 28 + 1)])
            })
    }

    /// A searcher whose extra connections are the given fakes, in order; then opening fails.
    private func searcher(_ primary: FakeIMAP, extras: [FakeIMAP], maxConnections: Int? = nil) -> (
        Searcher, opened: Counter
    ) {
        let opened = Counter()
        var searcher = Searcher(primary: reader(primary))
        if let maxConnections { searcher.maxConnections = maxConnections }
        searcher.openExtra = {
            let index = opened.next()
            guard index < extras.count else { throw IMAPFailure.noAnswer(code: "CONNECT_FAILED") }
            return reader(extras[index])
        }
        return (searcher, opened)
    }

    @Test func spreadsFoldersOverExtraConnectionsAndLogsEveryOneOut() async throws {
        let boxes = many(40)
        let primary = FakeIMAP(boxes).slow()
        let extras = (0..<4).map { _ in FakeIMAP(boxes).slow() }
        let (searcher, opened) = searcher(primary, extras: extras)

        let result = try await searcher.search(criteria(limit: 50))

        #expect(opened.value == 4)
        #expect(result.complete)
        #expect(result.foldersSearched == 40)
        #expect(result.total == 40)
        #expect(result.connections == 5)
        #expect(result.messages.count == 40)
        for extra in extras {
            #expect(!extra.examined.isEmpty)
            #expect(extra.onlyRead)
            try await extra.waitForLogout()
            #expect(extra.calls.contains("LOGOUT"))
        }
        // The caller closes the primary connection itself.
        #expect(!primary.calls.contains("LOGOUT"))
        #expect(Set(([primary] + extras).flatMap(\.examined)).count == 40)
    }

    @Test func neverUsesMoreThanTheConnectionLimitTheMainOneIncluded() async throws {
        let boxes = many(200)
        let extras = (0..<20).map { _ in FakeIMAP(boxes).slow() }
        let (searcher, opened) = searcher(FakeIMAP(boxes).slow(), extras: extras)
        let result = try await searcher.search(criteria())
        #expect(opened.value == AllFoldersSearch.maxConnections - 1)
        #expect(result.complete)
        #expect(result.foldersSearched == 200)
        #expect(result.connections == AllFoldersSearch.maxConnections)
    }

    @Test func spreadsFetchingTheResultsOverTheConnectionsKeepingTheMergedOrder() async throws {
        let boxes = many(20)
        let primary = FakeIMAP(boxes).slow()
        let extra = FakeIMAP(boxes).slow()
        let (searcher, _) = searcher(primary, extras: [extra], maxConnections: 2)
        let result = try await searcher.search(criteria())
        #expect(primary.summaryFetches > 0)
        #expect(extra.summaryFetches > 0)
        #expect(primary.summaryFetches + extra.summaryFetches == 20)
        #expect(result.messages.map(\.summary.uid) == (1...20).reversed())
    }

    @Test func reportsAnAuthFailureWhileFetchingTheResults() async throws {
        let fake = FakeIMAP(many(5))
        fake.state.withLock { state in
            state.onFetch = { items in
                if items.contains(.envelope) { throw IMAPFailure.authenticationRejected }
            }
        }
        await #expect(throws: IMAPFailure.authenticationRejected) {
            try await Searcher(primary: reader(fake)).search(criteria())
        }
    }

    @Test func opensNoExtraConnectionsForAHandfulOfFolders() async throws {
        let boxes = many(5)
        let (searcher, opened) = searcher(FakeIMAP(boxes), extras: [FakeIMAP(boxes)])
        let result = try await searcher.search(criteria())
        #expect(opened.value == 0)
        #expect(result.complete)
        #expect(result.connections == 1)
        #expect(result.foldersSearched == 5)
    }

    @Test func carriesOnWithFewerConnectionsWhenExtrasCannotConnect() async throws {
        let (searcher, opened) = searcher(FakeIMAP(many(40)), extras: [])
        let result = try await searcher.search(criteria())
        #expect(opened.value == 4)
        #expect(result.complete)
        #expect(result.connections == 1)
        #expect(result.foldersSearched == 40)
    }

    @Test func doesNotWaitForAConnectionThatIsStillConnectingOnceTheWorkIsDone() async throws {
        let boxes = many(40)
        let late = FakeIMAP(boxes)
        let connected = Mutex(false)
        var searcher = Searcher(primary: reader(FakeIMAP(boxes)))
        searcher.maxConnections = 2
        searcher.openExtra = {
            while !connected.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
            return reader(late)
        }
        let result = try await searcher.search(criteria())
        #expect(result.complete)
        #expect(result.connections == 1)
        #expect(result.foldersSearched == 40)
        connected.withLock { $0 = true }
        try await late.waitForLogout()
        #expect(late.calls == ["LOGOUT"])
    }

    @Test func leavesTheFoldersToOtherConnectionsWhenOneConnectionDies() async throws {
        let boxes = many(40)
        let dead = FakeIMAP(boxes)
        dead.failEverySearch(.noAnswer(code: "CONNECTION_CLOSED"))
        let (searcher, _) = searcher(FakeIMAP(boxes).slow(), extras: [dead], maxConnections: 2)
        let result = try await searcher.search(criteria(limit: 50))
        #expect(result.failedFolders.count == 3)
        #expect(result.foldersSearched == 37)
        #expect(result.foldersNotSearched.count == 0)
        #expect(!result.complete)
    }

    @Test func fetchesTheResultsOnAnotherConnectionWhenTheMainOneDropsAtTheEnd() async throws {
        let boxes = many(10)
        let primary = FakeIMAP(boxes)
        let extra = FakeIMAP(boxes).slow()
        // The main connection takes one folder and drops while the other searches the rest.
        primary.state.withLock { state in
            state.onSearch = { [primary, extra] _, _ in
                primary.state.withLock { $0.failures["EXAMINE"] = .noAnswer(code: "CONNECTION_CLOSED") }
                for _ in 0..<1000 where extra.examined.count < 9 {
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw IMAPFailure.noAnswer(code: "CONNECTION_CLOSED")
            }
        }
        let (searcher, _) = searcher(primary, extras: [extra], maxConnections: 2)
        let result = try await searcher.search(criteria())
        #expect(result.failedFolders.count == 1)
        #expect(result.foldersSearched == 9)
        #expect(!result.complete)
        #expect(result.connections == 2)
        #expect(result.messages.count == 9)
    }

    @Test func triesTheNextConnectionWhenTheChosenOneDropsBeforeTheResults() async throws {
        let boxes = many(10)
        let primary = FakeIMAP(boxes).slow()
        primary.state.withLock { state in
            // Only the second pass asks for envelopes.
            state.onFetch = { items in
                if items.contains(.envelope) { throw IMAPFailure.noAnswer(code: "CONNECTION_CLOSED") }
            }
        }
        let (searcher, _) = searcher(primary, extras: [FakeIMAP(boxes).slow()], maxConnections: 2)
        let result = try await searcher.search(criteria())
        #expect(result.complete)
        #expect(result.connections == 2)
        #expect(result.messages.count == 10)
    }

    @Test func reportsWhatItFoundWhenItsOnlyConnectionGivesUpPartWay() async throws {
        let fake = FakeIMAP(many(6))
        fake.state.withLock { state in
            state.onSearch = { call, _ in
                if call > 1 { throw IMAPFailure.noAnswer(code: "CONNECTION_CLOSED") }
                return nil
            }
        }
        let result = try await Searcher(primary: reader(fake)).search(criteria())
        #expect(result.foldersSearched == 1)
        #expect(result.total == 1)
        #expect(!result.complete)
        #expect(result.failedFolders.count == 3)
        #expect(result.foldersNotSearched.count == 2)
        #expect(result.messages.count == 1)
    }

    @Test func failsWhenEveryConnectionGivesUpBeforeSearchingAnything() async throws {
        let fake = FakeIMAP(many(6))
        fake.failEverySearch(.noAnswer(code: "CONNECTION_CLOSED"))
        await #expect(throws: IMAPFailure.noAnswer(code: "CONNECTION_CLOSED")) {
            try await Searcher(primary: reader(fake)).search(criteria())
        }
    }

    @Test func stopsEveryConnectionOnAnAuthFailure() async throws {
        let boxes = many(40)
        let primary = FakeIMAP(boxes).slow()
        let extra = FakeIMAP(boxes)
        extra.failEverySearch(.authenticationRejected)
        let (searcher, _) = searcher(primary, extras: [extra], maxConnections: 2)
        await #expect(throws: IMAPFailure.authenticationRejected) {
            try await searcher.search(criteria())
        }
        #expect(primary.examined.count < 40)
    }
}
