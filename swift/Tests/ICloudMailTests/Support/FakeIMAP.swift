import Foundation
import Synchronization

@testable import ICloudMail

/// An in-memory mailbox behind the narrow IMAP protocols, recording every call made to it.
final class FakeIMAP: IMAPWriteClient {
    struct Stored: Sendable {
        var message: IMAPMessage
        /// Part number to its stored (transfer-encoded) bytes.
        var parts: [String: Data] = [:]
    }

    struct State: Sendable {
        var capabilities: Set<String> = ["IMAP4REV1", "UIDPLUS"]
        var folders: [IMAPFolder] = []
        var mail: [String: [Stored]] = [:]
        var uidValidity: [String: UInt32] = [:]
        var calls: [String] = []
        var open: String?
        /// Calls (by their first word) that fail, and how.
        var failures: [String: IMAPFailure] = [:]
        /// When false, COPY succeeds without saying where the copy went.
        var confirmsCopies = true
        var nextUID: UInt32 = 100
        /// What SEARCH answers, whatever is asked, when set.
        var searchResult: [UInt32]?
        /// Folders whose STATUS the server refuses.
        var refusedStatus: Set<String> = []
        /// Every search asked for, in order.
        var searches: [IMAPSearchQuery] = []
        /// What SEARCH answers in one folder, whatever is asked.
        var searchResults: [String: [UInt32]] = [:]
        /// Runs before each search with its number (from 1) and the open folder. It can wait, throw,
        /// or answer for the search; nil leaves the answer to the fake.
        var onSearch: (@Sendable (_ call: Int, _ folder: String) async throws -> [UInt32]?)?
        /// Runs before each fetch.
        var onFetch: (@Sendable (IMAPFetchItems) async throws -> Void)?
        /// Every fetch asked for: the folder, the UIDs and whether it was for summaries.
        var fetches: [(folder: String, uids: [UInt32], summaries: Bool)] = []
    }

    let state: Mutex<State>

    init(_ state: State = State()) { self.state = Mutex(state) }

    var calls: [String] { state.withLock { $0.calls } }

    private func note(_ call: String) throws {
        try state.withLock { state in
            state.calls.append(call)
            let word = String(call.split(separator: " ").first ?? "")
            if let failure = state.failures[word] { throw failure }
        }
    }

    func capabilities() async -> Set<String> { state.withLock { $0.capabilities } }
    func serverIdentity() async -> (name: String?, vendor: String?, version: String?) { ("Fake", nil, nil) }

    func list(counts: Bool) async throws -> [IMAPFolder] {
        try note("LIST")
        return state.withLock { state in
            state.folders.map { folder in
                var folder = folder
                if counts, folder.selectable {
                    let mail = state.mail[folder.path] ?? []
                    folder.messages = mail.count
                    folder.unseen = mail.filter { !$0.message.flags.contains("\\Seen") }.count
                }
                return folder
            }
        }
    }

    func status(of path: String) async throws -> IMAPStatus? {
        try note("STATUS \(path)")
        return state.withLock { state in
            guard state.folders.contains(where: { $0.path == path && $0.selectable }),
                !state.refusedStatus.contains(path)
            else { return nil }
            let mail = state.mail[path] ?? []
            return IMAPStatus(
                messages: mail.count, unseen: mail.filter { !$0.message.flags.contains("\\Seen") }.count,
                uidNext: (mail.map(\.message.uid).max() ?? 0) + 1, uidValidity: state.uidValidity[path] ?? 1)
        }
    }

    private func open(_ path: String, _ verb: String) throws -> UInt32? {
        try note("\(verb) \(path)")
        return try state.withLock { state in
            guard state.folders.contains(where: { $0.path == path && $0.selectable }) else {
                throw IMAPFailure.noSuchMailbox
            }
            state.open = path
            return state.uidValidity[path] ?? 1
        }
    }

    func examine(_ path: String) async throws { _ = try open(path, "EXAMINE") }
    func select(_ path: String) async throws -> UInt32? { try open(path, "SELECT") }

    private func opened() -> [Stored] { state.withLock { $0.mail[$0.open ?? ""] ?? [] } }

    func search(_ query: IMAPSearchQuery) async throws -> [UInt32] {
        try note("SEARCH")
        let (hook, folder, call) = state.withLock { state in
            state.searches.append(query)
            return (state.onSearch, state.open ?? "", state.searches.count)
        }
        if let hook, let answer = try await hook(call, folder) { return answer }
        if let fixed = state.withLock({ $0.searchResults[folder] ?? $0.searchResult }) { return fixed }
        return opened().filter { stored in
            let message = stored.message
            if query.unseen, message.flags.contains("\\Seen") { return false }
            if query.flagged, !message.flags.contains("\\Flagged") { return false }
            if let subject = query.subject,
                !(message.envelope.subject ?? "").localizedCaseInsensitiveContains(subject)
            {
                return false
            }
            if let range = query.uids, !range.contains(message.uid) { return false }
            return true
        }.map(\.message.uid)
    }

    func fetch(uids: [UInt32], items: IMAPFetchItems, headers: [String]) async throws -> [IMAPMessage] {
        try note("FETCH \(uids.count)")
        let hook = state.withLock { state in
            state.fetches.append((state.open ?? "", uids, items.contains(.envelope)))
            return state.onFetch
        }
        try await hook?(items)
        return opened().filter { uids.contains($0.message.uid) }.map(\.message)
    }

    func fetchPart(uid: UInt32, part: String, maxBytes: Int) async throws -> Data? {
        try note("FETCHPART \(uid) \(part) \(maxBytes)")
        return opened().first { $0.message.uid == uid }?.parts[part].map { $0.prefix(maxBytes) }
    }

    func logout() async { state.withLock { $0.calls.append("LOGOUT") } }

    func store(_ flag: SettableMailFlag, add: Bool, uid: UInt32) async throws {
        try note("STORE \(add ? "+" : "-")\(flag.rawValue) \(uid)")
        state.withLock { state in
            guard let folder = state.open,
                let index = state.mail[folder]?.firstIndex(where: { $0.message.uid == uid })
            else { return }
            if add {
                state.mail[folder]?[index].message.flags.insert(flag.rawValue)
            } else {
                state.mail[folder]?[index].message.flags.remove(flag.rawValue)
            }
        }
    }

    private func place(uid: UInt32, in destination: String, remove: Bool) throws -> UInt32? {
        try state.withLock { state in
            guard state.folders.contains(where: { $0.path == destination }) else {
                throw IMAPFailure.refused(code: "NO")
            }
            guard let folder = state.open,
                var stored = state.mail[folder]?.first(where: { $0.message.uid == uid })
            else { return nil }
            state.nextUID += 1
            stored.message.uid = state.nextUID
            state.mail[destination, default: []].append(stored)
            if remove { state.mail[folder]?.removeAll { $0.message.uid == uid } }
            return state.confirmsCopies ? state.nextUID : nil
        }
    }

    func move(uid: UInt32, to destination: String) async throws -> UInt32? {
        try note("MOVE \(uid) \(destination)")
        return try place(uid: uid, in: destination, remove: true)
    }

    func copy(uid: UInt32, to destination: String) async throws -> UInt32? {
        try note("COPY \(uid) \(destination)")
        return try place(uid: uid, in: destination, remove: false)
    }

    func removeCopied(uid: UInt32) async throws {
        try note("REMOVE \(uid)")
        state.withLock { state in
            guard let folder = state.open else { return }
            state.mail[folder]?.removeAll { $0.message.uid == uid }
        }
    }

    func appendDraft(_ message: Data, to folder: String) async throws -> UInt32? {
        try note("APPEND \(folder) \(message.count)")
        return state.withLock { state in
            state.nextUID += 1
            state.mail[folder, default: []].append(
                Stored(message: IMAPMessage(uid: state.nextUID, flags: ["\\Draft", "\\Seen"])))
            return state.nextUID
        }
    }
}

extension FakeIMAP.State {
    /// INBOX, Archive and Deleted Messages, with `mail` in INBOX.
    static func mailbox(_ mail: [FakeIMAP.Stored] = []) -> FakeIMAP.State {
        var state = FakeIMAP.State()
        state.folders = ["INBOX", "Archive", "Deleted Messages", "Drafts"].map {
            IMAPFolder(path: $0, delimiter: "/")
        }
        state.mail["INBOX"] = mail
        return state
    }
}

extension MailText {
    /// Marks what each function was given, so tests can see which one ran.
    static let marking = MailText(
        fromHTML: { "html(\($0))" }, tidy: { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
        strippingHiddenMarkup: { $0 })
}
