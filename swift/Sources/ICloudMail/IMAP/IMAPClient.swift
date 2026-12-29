import Foundation
import ICloudCore

// The narrow slice of IMAP the mail code is written against. Everything else in this module sees
// only these two protocols: the real connection (`IMAPConnection`) implements them, and tests pass
// a fake. A command that is not listed here cannot be sent.

/// What a failed IMAP command tells the caller. Never carries text the server or a socket sent.
enum IMAPFailure: Error, Sendable, Equatable {
    /// The server rejected the Apple ID or app-specific password.
    case authenticationRejected
    /// The mailbox named in the command does not exist.
    case noSuchMailbox
    /// The server answered NO or BAD: the command certainly did nothing.
    case refused(code: String)
    /// No answer came (a timeout, a dropped connection): the command may have run.
    case noAnswer(code: String)
}

/// One folder from LIST.
struct IMAPFolder: Sendable, Equatable {
    var path: String
    var delimiter: String
    /// False for `\Noselect` and `\NonExistent` folders.
    var selectable = true
    /// `\Sent`, `\Trash`... when LIST marks it.
    var specialUse: String?
    var subscribed = true
    /// Counters, when the listing asked for them and the server gave them.
    var messages: Int?
    var unseen: Int?
}

/// A folder's counters from STATUS.
struct IMAPStatus: Sendable, Equatable {
    var messages: Int?
    var unseen: Int?
    var uidNext: UInt32?
    var uidValidity: UInt32?
}

/// The SEARCH keys the tools use. Dates are compared by day, as IMAP does.
struct IMAPSearchQuery: Sendable, Equatable {
    var since: Date?
    var before: Date?
    var from: String?
    var to: String?
    var subject: String?
    var text: String?
    var unseen = false
    var flagged = false
    /// Only UIDs in this range.
    var uids: ClosedRange<UInt32>?
}

/// Which FETCH items to ask for. The UID always comes back.
struct IMAPFetchItems: OptionSet, Sendable {
    let rawValue: Int

    static let envelope = IMAPFetchItems(rawValue: 1 << 0)
    static let flags = IMAPFetchItems(rawValue: 1 << 1)
    static let internalDate = IMAPFetchItems(rawValue: 1 << 2)
    static let size = IMAPFetchItems(rawValue: 1 << 3)
    static let bodyStructure = IMAPFetchItems(rawValue: 1 << 4)

    static let summary: IMAPFetchItems = [.envelope, .flags, .internalDate, .size, .bodyStructure]
}

/// One node of a BODYSTRUCTURE tree.
struct IMAPBodyNode: Sendable, Equatable {
    /// Lower-case media type without parameters, such as `text/plain` or `multipart/mixed`.
    var type: String
    /// The part number to fetch. Nil for multiparts and for the root of a single-part message.
    var part: String?
    /// Content-Type parameters, names in lower case.
    var parameters: [String: String] = [:]
    /// The disposition as sent, any case.
    var disposition: String?
    /// Content-Disposition parameters, names in lower case.
    var dispositionParameters: [String: String] = [:]
    /// The transfer encoding, as sent.
    var encoding: String?
    var size: Int?
    var contentID: String?
    var children: [IMAPBodyNode] = []
}

struct IMAPEnvelope: Sendable, Equatable {
    var subject: String?
    var date: Date?
    var from: [MailAddress] = []
    var to: [MailAddress] = []
    var cc: [MailAddress] = []
    var bcc: [MailAddress] = []
    var replyTo: [MailAddress] = []
    var messageID: String?
    var inReplyTo: String?
}

/// One message from FETCH. Only the items asked for are filled.
struct IMAPMessage: Sendable, Equatable {
    var uid: UInt32
    var envelope = IMAPEnvelope()
    /// Flags as sent, such as `\Seen`.
    var flags: Set<String> = []
    var internalDate: Date?
    var size: Int?
    var structure: IMAPBodyNode?
    /// The header fields asked for, as the raw header block.
    var headers = ""
}

/// An authenticated IMAP connection that can only read: EXAMINE, SEARCH, FETCH with BODY.PEEK.
protocol IMAPReadClient: Sendable {
    /// Capability names in upper case, such as `UIDPLUS`.
    func capabilities() async -> Set<String>
    func serverIdentity() async -> (name: String?, vendor: String?, version: String?)
    /// Every folder. With `counts`, each selectable folder's MESSAGES and UNSEEN too.
    func list(counts: Bool) async throws -> [IMAPFolder]
    /// Nil when the server refused the STATUS.
    func status(of path: String) async throws -> IMAPStatus?
    /// Opens the mailbox read-only.
    func examine(_ path: String) async throws
    /// UIDs matching the query in the open mailbox.
    func search(_ query: IMAPSearchQuery) async throws -> [UInt32]
    func fetch(uids: [UInt32], items: IMAPFetchItems, headers: [String]) async throws -> [IMAPMessage]
    /// The first `maxBytes` bytes of one part as stored (still transfer-encoded), fetched with
    /// BODY.PEEK. Nil when the message has no such part.
    func fetchPart(uid: UInt32, part: String, maxBytes: Int) async throws -> Data?
    /// LOGOUT, or just closing when that fails. Never throws.
    func logout() async
}

/// An IMAP connection that can also make the approved changes. There is no way to set `\Deleted`
/// on its own, to expunge a mailbox, or to delete one.
protocol IMAPWriteClient: IMAPReadClient {
    /// Opens the mailbox read-write. Returns its UIDVALIDITY when the server says it.
    func select(_ path: String) async throws -> UInt32?
    /// Adds or removes one of the two settable flags on one message of the open mailbox.
    func store(_ flag: SettableMailFlag, add: Bool, uid: UInt32) async throws
    /// `UID MOVE`, for servers that have it. Returns the new UID when the server reports it.
    func move(uid: UInt32, to destination: String) async throws -> UInt32?
    /// `UID COPY`. Returns the copy's UID only when COPYUID names this source UID.
    func copy(uid: UInt32, to destination: String) async throws -> UInt32?
    /// Removes one message whose copy was confirmed: `\Deleted` on that UID, then `UID EXPUNGE`
    /// of that UID alone. Refuses without UIDPLUS.
    func removeCopied(uid: UInt32) async throws
    /// APPEND with `\Draft` and `\Seen`. Returns the new UID when the server reports it.
    func appendDraft(_ message: Data, to folder: String) async throws -> UInt32?
}

extension IMAPFailure {
    /// The error tools see. Auth failures and missing folders get their own cases; the rest is
    /// "iCloud could not be reached" with a short code for the log.
    func asICloudError(_ advice: MailAdvice) -> ICloudError {
        switch self {
        case .authenticationRejected: .authenticationRejected
        case .noSuchMailbox:
            .notFound("That folder does not exist. \(advice.listFolders)")
        case .refused(let code), .noAnswer(let code): .unavailable(.init(code: code))
        }
    }
}
