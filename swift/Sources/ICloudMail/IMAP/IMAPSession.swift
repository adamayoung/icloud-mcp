import Foundation
import ICloudCore
import NIOCore
import NIOIMAPCore
import OrderedCollections
import Synchronization

/// The real IMAP client: one logged-in connection, and the only place in the package that builds
/// IMAP commands. Every command it can send is in this file:
///
/// LOGIN, CAPABILITY, ID, LIST, LSUB, STATUS, EXAMINE, SELECT, UID SEARCH, UID FETCH (bodies only
/// with BODY.PEEK), UID STORE of `\Seen` or `\Flagged`, UID MOVE, UID COPY, APPEND of a draft,
/// LOGOUT, and, in ``removeCopied(uid:)`` alone, `\Deleted` plus UID EXPUNGE of one UID.
final class IMAPSession: IMAPWriteClient {
    /// Most folders, search matches and header bytes one answer may hold. Past these the
    /// connection is dropped: the server is not behaving like a mail server.
    static let maxFolders = 10_000
    static let maxSearchMatches = 1_000_000
    static let maxHeaderBytes = 256 * 1024

    private struct State {
        var capabilities: Set<String> = []
        var identity: (name: String?, vendor: String?, version: String?)?
        /// Folder names exactly as LIST sent them, for names that are not valid modified UTF-7.
        var listedNames: [String: MailboxName] = [:]
    }

    private let connection: IMAPConnection
    private let state = Mutex(State())

    private init(connection: IMAPConnection) { self.connection = connection }

    /// Connects and logs in. Throws ``IMAPFailure/authenticationRejected`` when the server says
    /// no to the credentials. On any failure the connection is closed before this returns.
    static func open(
        host: String, port: Int, security: IMAPConnection.Security, credentials: AppleCredentials,
        limits: IMAPConnection.Limits = .init()
    ) async throws -> IMAPSession {
        let (connection, greeting) = try await IMAPConnection.open(
            host: host, port: port, security: security, limits: limits)
        let session = IMAPSession(connection: connection)
        do {
            try await session.login(credentials, greeting: greeting)
            return session
        } catch {
            await connection.close()
            throw error
        }
    }

    private func login(_ credentials: AppleCredentials, greeting: UntaggedStatus) async throws {
        // The one place the password is read: handed to the encoder and nowhere else.
        let answer = try await connection.run(
            .login(username: credentials.appleID, password: credentials.appPassword))
        switch answer {
        case .ok(let text):
            if case .capability(let list)? = text.code {
                note(list)
            } else {
                // What the greeting listed is from before login, so ask again.
                _ = try await connection.run(.capability) { response in
                    if case .untagged(.capabilityData(let list)) = response { self.note(list) }
                }
            }
        case .no(let text):
            // A server that is busy or broken has not judged the password.
            switch text.code {
            case .unavailable?, .serverBug?, .inUse?, .limit?, .contactAdmin?:
                throw IMAPFailure.refused(code: "LOGIN_UNAVAILABLE")
            default: throw IMAPFailure.authenticationRejected
            }
        case .bad: throw IMAPFailure.refused(code: "LOGIN_REFUSED")
        }
    }

    private func note(_ list: [Capability]) {
        let names = Set(list.map { String($0).uppercased() })
        state.withLock { $0.capabilities = names }
    }

    func capabilities() async -> Set<String> { state.withLock { $0.capabilities } }

    func serverIdentity() async -> (name: String?, vendor: String?, version: String?) {
        if let known = state.withLock({ $0.identity }) { return known }
        var identity: (name: String?, vendor: String?, version: String?) = (nil, nil, nil)
        if await capabilities().contains("ID") {
            // `ID NIL`: ask who the server is without saying anything about this client.
            _ = try? await connection.run(.id([:])) { response in
                guard case .untagged(.id(let fields)) = response else { return }
                for (key, value) in fields {
                    switch key.lowercased() {
                    case "name": identity.name = value
                    case "vendor": identity.vendor = value
                    case "version": identity.version = value
                    default: break
                    }
                }
            }
        }
        let found = identity
        state.withLock { $0.identity = found }
        return found
    }

    func logout() async {
        await connection.logout()
        await connection.close()
    }

    // MARK: Folders

    func list(counts: Bool) async throws -> [IMAPFolder] {
        let capabilities = await capabilities()
        let withStatus = counts && capabilities.contains("LIST-STATUS")
        var folders: [IMAPFolder] = []
        var names: [String: MailboxName] = [:]
        var statuses: [String: MailboxStatus] = [:]
        let options: [ReturnOption] = withStatus ? [.statusOption([.messageCount, .unseenCount])] : []
        let everything = MailboxPatterns.mailbox(ByteBuffer(string: "*"))
        let answer = try await connection.run(
            .list(nil, reference: MailboxName(ByteBuffer()), everything, options)
        ) {
            response in
            switch response {
            case .untagged(.mailboxData(.list(let info))):
                guard folders.count < Self.maxFolders else {
                    throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE")
                }
                let folder = IMAPConversions.folder(info)
                names[folder.path] = info.path.name
                folders.append(folder)
            case .untagged(.mailboxData(.status(let name, let status))):
                statuses[IMAPConversions.path(name)] = status
            default: break
            }
        }
        try Self.require(answer, "LIST_REFUSED")

        // Servers without LIST-EXTENDED (iCloud) say which folders are subscribed through LSUB.
        var subscribed: Set<String> = []
        let lsub = try await connection.run(
            .lsub(reference: MailboxName(ByteBuffer()), pattern: ByteBuffer(string: "*"))
        ) {
            response in
            if case .untagged(.mailboxData(.lsub(let info))) = response, subscribed.count < Self.maxFolders {
                subscribed.insert(IMAPConversions.path(info.path.name))
            }
        }
        let knowsSubscriptions: Bool
        if case .ok = lsub { knowsSubscriptions = true } else { knowsSubscriptions = false }

        let marksSpecialUse = capabilities.contains("SPECIAL-USE")
        var taken: Set<String> = Set(folders.compactMap(\.specialUse))
        for index in folders.indices {
            let path = folders[index].path
            // INBOX is always there, whatever LSUB says.
            if knowsSubscriptions {
                folders[index].subscribed = subscribed.contains(path) || path.uppercased() == "INBOX"
            }
            if let status = statuses[path] {
                folders[index].messages = status.messageCount
                folders[index].unseen = status.unseenCount
            }
            if folders[index].specialUse == nil, folders[index].selectable {
                let guess = IMAPConversions.specialUse(named: path, marked: marksSpecialUse)
                if let guess, !taken.contains(guess) {
                    folders[index].specialUse = guess
                    taken.insert(guess)
                }
            }
        }
        let listed = names
        state.withLock { $0.listedNames = listed }

        // No LIST-STATUS, or the server left folders out of it: ask folder by folder.
        if counts {
            for index in folders.indices
            where folders[index].selectable && statuses[folders[index].path] == nil {
                guard let status = try await status(of: folders[index].path) else { continue }
                folders[index].messages = status.messages
                folders[index].unseen = status.unseen
            }
        }
        return folders
    }

    func status(of path: String) async throws -> IMAPStatus? {
        var found: MailboxStatus?
        let attributes: [MailboxAttribute] = [.messageCount, .unseenCount, .uidNext, .uidValidity]
        let answer = try await connection.run(.status(try name(path), attributes)) { response in
            if case .untagged(.mailboxData(.status(_, let status))) = response { found = status }
        }
        guard case .ok = answer, let found else { return nil }
        return IMAPStatus(
            messages: found.messageCount, unseen: found.unseenCount, uidNext: found.nextUID.map(\.rawValue),
            uidValidity: found.uidValidity.map { UInt32($0) })
    }

    func examine(_ path: String) async throws {
        _ = try await open(path, command: .examine(try name(path)))
    }

    func select(_ path: String) async throws -> UInt32? {
        try await open(path, command: .select(try name(path)))
    }

    private func open(_ path: String, command: Command) async throws -> UInt32? {
        var validity: UInt32?
        let answer = try await connection.run(command) { response in
            if case .untagged(.conditionalState(.ok(let text))) = response,
                case .uidValidity(let value)? = text.code
            {
                validity = UInt32(value)
            }
        }
        switch answer {
        case .ok: return validity
        case .no(let text):
            switch text.code {
            case .unavailable?, .serverBug?, .inUse?, .limit?, .contactAdmin?, .noPermission?:
                throw IMAPFailure.refused(code: "OPEN_REFUSED")
            default: throw IMAPFailure.noSuchMailbox
            }
        case .bad: throw IMAPFailure.refused(code: "OPEN_REFUSED")
        }
    }

    /// The wire name of a folder: as LIST sent it when it was listed, modified UTF-7 otherwise.
    private func name(_ path: String) throws -> MailboxName {
        if let listed = state.withLock({ $0.listedNames[path] }) { return listed }
        guard let made = try? MailboxPath.makeRootMailbox(displayName: path) else {
            throw IMAPFailure.noSuchMailbox
        }
        return made.name
    }

    // MARK: Search and fetch

    func search(_ query: IMAPSearchQuery) async throws -> [UInt32] {
        let (key, needsCharset) = IMAPConversions.searchKey(query)
        let extended = await capabilities().contains("ESEARCH")
        var uids: [UInt32] = []
        let command = Command.uidSearch(
            key: key, charset: needsCharset ? CharacterSetName("UTF-8") : nil,
            returnOptions: extended ? [.all] : [])
        let answer = try await connection.run(command) { response in
            switch response {
            case .untagged(.mailboxData(.search(let found, _))):
                guard uids.count + found.count <= Self.maxSearchMatches else {
                    throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE")
                }
                uids += found.map(\.rawValue)
            case .untagged(.mailboxData(.extendedSearch(let found))):
                for range in found.matchedUIDs?.ranges ?? [] {
                    let (low, high) = (range.range.lowerBound.rawValue, range.range.upperBound.rawValue)
                    guard uids.count + Int(high - low) < Self.maxSearchMatches else {
                        throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE")
                    }
                    uids += Array(low...high)
                }
            default: break
            }
        }
        try Self.require(answer, "SEARCH_REFUSED")
        return uids
    }

    func fetch(uids: [UInt32], items: IMAPFetchItems, headers: [String]) async throws -> [IMAPMessage] {
        guard let set = Self.set(uids) else { return [] }
        var attributes: [FetchAttribute] = [.uid]
        if items.contains(.envelope) { attributes.append(.envelope) }
        if items.contains(.flags) { attributes.append(.flags) }
        if items.contains(.internalDate) { attributes.append(.internalDate) }
        if items.contains(.size) { attributes.append(.rfc822Size) }
        if items.contains(.bodyStructure) { attributes.append(.bodyStructure(extensions: true)) }
        // PEEK, always: a fetch must never set `\Seen`.
        if !headers.isEmpty { attributes.append(.bodySection(peek: true, .headerFields(headers), nil)) }

        var messages: [IMAPMessage] = []
        var current: IMAPMessage?
        var streamed = Data()
        let answer = try await connection.run(.uidFetch(.set(set), attributes, [])) { response in
            guard case .fetch(let part) = response else { return }
            switch part {
            case .start, .startUID: current = IMAPMessage(uid: 0)
            case .simpleAttribute(let attribute): IMAPConversions.apply(attribute, to: &current)
            case .streamingBegin: streamed = Data()
            case .streamingBytes(let bytes):
                guard streamed.count + bytes.readableBytes <= Self.maxHeaderBytes else {
                    throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE")
                }
                streamed.append(contentsOf: bytes.readableBytesView)
            case .streamingEnd: current?.headers = String(decoding: streamed, as: UTF8.self)
            case .finish:
                // Flag changes the server volunteers carry no UID: they are not what was asked.
                if let message = current, message.uid != 0 { messages.append(message) }
                current = nil
            }
        }
        try Self.require(answer, "FETCH_REFUSED")
        return messages
    }

    func fetchPart(uid: UInt32, part: String, maxBytes: Int) async throws -> Data? {
        let numbers = part.split(separator: ".").compactMap { Int($0) }
        guard !numbers.isEmpty,
            numbers.count == part.split(separator: ".", omittingEmptySubsequences: false).count,
            numbers.allSatisfy({ $0 > 0 }), maxBytes > 0, let last = UInt32(exactly: maxBytes - 1),
            let set = Self.set([uid])
        else { return nil }
        let section = SectionSpecifier(part: .init(numbers), kind: .complete)
        var data: Data?
        // PEEK, always: a download must never set `\Seen`.
        let attributes: [FetchAttribute] = [.uid, .bodySection(peek: true, section, 0...last)]
        let answer = try await connection.run(.uidFetch(.set(set), attributes, [])) { response in
            guard case .fetch(let piece) = response else { return }
            switch piece {
            case .streamingBegin(let kind, let count):
                guard case .body = kind else { return }
                // More than was asked for: do not buffer it.
                guard count <= maxBytes else { throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE") }
                data = Data()
            case .streamingBytes(let bytes):
                guard (data?.count ?? 0) + bytes.readableBytes <= maxBytes else {
                    throw IMAPFailure.noAnswer(code: "RESPONSE_TOO_LARGE")
                }
                data?.append(contentsOf: bytes.readableBytesView)
            default: break
            }
        }
        try Self.require(answer, "FETCH_REFUSED")
        return data
    }

    // MARK: Writes

    func store(_ flag: SettableMailFlag, add: Bool, uid: UInt32) async throws {
        guard let set = Self.set([uid]) else { return }
        let wire: Flag
        switch flag {
        case .seen: wire = .seen
        case .flagged: wire = .flagged
        }
        let change: StoreFlags = add ? .add(silent: true, list: [wire]) : .remove(silent: true, list: [wire])
        try Self.require(try await connection.run(.uidStore(.set(set), [], .flags(change))), "STORE_REFUSED")
    }

    func move(uid: UInt32, to destination: String) async throws -> UInt32? {
        guard let set = Self.set([uid]) else { return nil }
        var copied: UInt32?
        let answer = try await connection.run(.uidMove(.set(set), try name(destination))) { response in
            // MOVE reports COPYUID in an untagged OK before the message is removed.
            if case .untagged(.conditionalState(.ok(let text))) = response {
                copied = IMAPConversions.copiedUID(text.code, source: uid) ?? copied
            }
        }
        guard case .ok(let text) = answer else { throw IMAPFailure.refused(code: "MOVE_REFUSED") }
        return IMAPConversions.copiedUID(text.code, source: uid) ?? copied
    }

    func copy(uid: UInt32, to destination: String) async throws -> UInt32? {
        guard let set = Self.set([uid]) else { return nil }
        let answer = try await connection.run(.uidCopy(.set(set), try name(destination)))
        guard case .ok(let text) = answer else { throw IMAPFailure.refused(code: "COPY_REFUSED") }
        return IMAPConversions.copiedUID(text.code, source: uid)
    }

    /// The second half of a move on a server without MOVE, and the only expunge in the package.
    /// `UID EXPUNGE` names the one UID, so nothing else that happens to be marked is removed.
    func removeCopied(uid: UInt32) async throws {
        guard await capabilities().contains("UIDPLUS"), let set = Self.set([uid]) else {
            throw IMAPFailure.refused(code: "NO_UIDPLUS")
        }
        let marked = try await connection.run(
            .uidStore(.set(set), [], .flags(.add(silent: true, list: [.deleted]))))
        try Self.require(marked, "STORE_REFUSED")
        guard case .ok = try await connection.run(.uidExpunge(.set(set))) else {
            // Not removed, so take the mark off again: left on, another mail app's clean-up would
            // delete the original for good.
            _ = try await connection.run(
                .uidStore(.set(set), [], .flags(.remove(silent: true, list: [.deleted]))))
            throw IMAPFailure.refused(code: "EXPUNGE_REFUSED")
        }
    }

    func appendDraft(_ message: Data, to folder: String) async throws -> UInt32? {
        let answer = try await connection.append(message, to: try name(folder), flags: [.draft, .seen])
        guard case .ok(let text) = answer else { throw IMAPFailure.refused(code: "APPEND_REFUSED") }
        guard case .uidAppend(let appended)? = text.code else { return nil }
        return appended.uids.set.min()?.rawValue
    }

    // MARK: Helpers

    private static func require(_ answer: TaggedResponse.State, _ code: String) throws {
        guard case .ok = answer else { throw IMAPFailure.refused(code: code) }
    }

    private static func set(_ uids: [UInt32]) -> MessageIdentifierSetNonEmpty<UID>? {
        let ranges = uids.filter { $0 > 0 }.map { MessageIdentifierRange(UID(rawValue: $0)) }
        return MessageIdentifierSetNonEmpty(set: MessageIdentifierSet(ranges))
    }
}

/// A logged-in connection seen as read-only: what read tools and the all-folders search get, so
/// nothing they call can reach SELECT, STORE, COPY, MOVE, EXPUNGE or APPEND.
struct ReadOnlyIMAPSession: IMAPReadClient {
    let session: IMAPSession

    func capabilities() async -> Set<String> { await session.capabilities() }
    func serverIdentity() async -> (name: String?, vendor: String?, version: String?) {
        await session.serverIdentity()
    }
    func list(counts: Bool) async throws -> [IMAPFolder] { try await session.list(counts: counts) }
    func status(of path: String) async throws -> IMAPStatus? { try await session.status(of: path) }
    func examine(_ path: String) async throws { try await session.examine(path) }
    func search(_ query: IMAPSearchQuery) async throws -> [UInt32] { try await session.search(query) }
    func fetch(uids: [UInt32], items: IMAPFetchItems, headers: [String]) async throws -> [IMAPMessage] {
        try await session.fetch(uids: uids, items: items, headers: headers)
    }
    func fetchPart(uid: UInt32, part: String, maxBytes: Int) async throws -> Data? {
        try await session.fetchPart(uid: uid, part: part, maxBytes: maxBytes)
    }
    func logout() async { await session.logout() }
}
