public import ICloudCore

/// One authenticated IMAP connection that can only read.
///
/// Mailboxes are opened with EXAMINE and bodies fetched with BODY.PEEK, so nothing here can set
/// `\Seen` or change a mailbox. There is deliberately no write method on this protocol: writes
/// have their own type, ``MailWriteSession``, and code that only holds a read session cannot reach
/// them. Errors are ``ICloudError``.
public protocol MailReadSession: Sendable {
    /// What the server announced at login.
    var serverInfo: MailServerInfo { get async }

    func folders() async throws -> [MailFolder]

    /// A folder's UID counters, read with STATUS without selecting it.
    func mailboxState(of folder: String) async throws -> MailboxState

    /// One page of matches in one folder, newest first by received date.
    func search(_ search: MailSearch) async throws -> MailSearchPage

    /// The whole message, with its body as text cut at `maxBodyCharacters`.
    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo]

    /// Downloads one listed attachment part. Refuses parts that are not attachments and anything
    /// over `maxBytes` decoded, before or while downloading.
    func downloadAttachment(
        in folder: String,
        uid: UInt32,
        part: String,
        maxBytes: Int
    ) async throws -> DownloadedMailAttachment

    /// Messages with `uids.lowerBound <= uid < uids.upperBound`, newest first, at most `limit`.
    func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage

    /// The message a write would act on, for its preview.
    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef

    /// The path of the account's Trash, Archive or Drafts folder.
    func path(of folder: SpecialMailFolder) async throws -> String

    /// What a reply draft needs from the original.
    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource
}

/// One authenticated IMAP connection that can also make the approved changes, and no others.
///
/// Mail is never sent and never permanently deleted. Nothing here sets `\Deleted`, empties a
/// folder or deletes one. The only expunge is inside `move`, for servers without MOVE (iCloud):
/// `UID EXPUNGE` of the one moved UID, only after COPYUID confirmed the copy, and only with UIDPLUS.
public protocol MailWriteSession: MailReadSession {
    /// Adds or removes `\Seen` or `\Flagged` on one message.
    func setFlag(_ flag: SettableMailFlag, on: Bool, for message: MessageRef) async throws

    /// Moves one message. Archive and "delete" are moves to the Archive and Trash folders.
    func move(_ message: MessageRef, to destination: String) async throws -> MailMoveResult

    /// Saves a draft to the Drafts folder. It is never sent.
    func saveDraft(_ draft: MailDraft, in draftsFolder: String) async throws -> MailMoveResult
}

/// Opens IMAP connections for one tool call and always closes them before returning.
///
/// Nothing is pooled or shared between calls. Tests pass a fake.
public protocol MailConnecting: Sendable {
    /// Runs `work` on one fresh read-only connection, then logs out.
    func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result

    /// Runs `work` on one fresh connection that can write, then logs out. Only a confirmed write
    /// and its preview use this.
    func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result

    /// Searches every folder in scope and merges the matches newest first. This is the one call
    /// that may open more than one connection: at most ``AllFoldersSearch/maxConnections`` in all,
    /// every one logged out when it finishes.
    func searchAllFolders(
        _ search: AllFoldersSearch,
        credentials: AppleCredentials
    ) async throws -> AllFoldersSearchResult

    /// Connects and logs in, and does nothing else. Throws ``ICloudError/authenticationRejected``
    /// when iCloud rejects the credentials. Sign-in uses this as its credential check.
    func verifyLogin(_ credentials: AppleCredentials) async throws

    /// Checks the connection step by step. Never selects a mailbox or changes anything, and never
    /// throws: a failure is a failed step.
    func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis
}

/// The result of checking the IMAP connection: connect, log in, LIST and STATUS of the inbox.
public struct MailDiagnosis: Sendable, Equatable {
    public var ok: Bool
    public var host: String
    public var port: Int
    public var authenticated: Bool
    public var steps: [DiagnosisStep]
    public var server: MailServerInfo?

    public init(
        ok: Bool,
        host: String,
        port: Int,
        authenticated: Bool,
        steps: [DiagnosisStep],
        server: MailServerInfo? = nil
    ) {
        self.ok = ok
        self.host = host
        self.port = port
        self.authenticated = authenticated
        self.steps = steps
        self.server = server
    }
}
