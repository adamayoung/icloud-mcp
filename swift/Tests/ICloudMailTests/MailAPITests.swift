import ICloudCore
import ICloudMail
import Testing

/// A mail service written outside the module, as tool tests and the real client will be. If the
/// public API cannot be implemented or called from here, this file does not compile.
struct FakeSession: MailWriteSession {
    var serverInfo: MailServerInfo { MailServerInfo(capabilities: ["IMAP4rev1", "UIDPLUS"]) }

    func folders() async throws -> [MailFolder] {
        [
            MailFolder(
                path: "INBOX", name: "INBOX", delimiter: "/", specialUse: "\\Inbox", subscribed: true,
                selectable: true, messages: 1, unseen: 0)
        ]
    }

    func mailboxState(of folder: String) async throws -> MailboxState {
        MailboxState(path: folder, uidValidity: 7, uidNext: 2, messages: 1)
    }

    func search(_ search: MailSearch) async throws -> MailSearchPage {
        MailSearchPage(
            folder: search.folder, total: 0, offset: search.offset, limit: search.limit, messages: [])
    }

    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
        throw ICloudError.notFound("No message with UID \(uid) in \"\(folder)\"")
    }

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] { [] }

    func downloadAttachment(
        in folder: String, uid: UInt32, part: String, maxBytes: Int
    ) async throws -> DownloadedMailAttachment {
        throw ICloudError.limitExceeded("Too big")
    }

    func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage {
        NewMailPage(total: 0, messages: [])
    }

    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef {
        MessageRef(
            folder: folder, uid: uid, uidValidity: 7, subject: "Hello", from: [], date: nil, seen: false,
            flagged: false, draft: false)
    }

    func path(of folder: SpecialMailFolder) async throws -> String { "Deleted Messages" }

    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
        MailReplySource(
            ref: try await messageRef(in: folder, uid: uid), replyTo: [], to: [], cc: [], body: "")
    }

    func setFlag(_ flag: SettableMailFlag, on: Bool, for message: MessageRef) async throws {}

    func move(_ message: MessageRef, to destination: String) async throws -> MailMoveResult {
        MailMoveResult(folder: destination, uid: 9)
    }

    func saveDraft(_ draft: MailDraft, in draftsFolder: String) async throws -> MailMoveResult {
        MailMoveResult(folder: draftsFolder)
    }
}

struct FakeMail: MailConnecting {
    func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result {
        try await work(FakeSession())
    }

    func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials,
        _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result {
        try await work(FakeSession())
    }

    func searchAllFolders(
        _ search: AllFoldersSearch, credentials: AppleCredentials
    ) async throws -> AllFoldersSearchResult {
        AllFoldersSearchResult(
            total: 0, offset: search.offset, limit: search.limit, messages: [], complete: true,
            foldersSearched: 1, foldersSkippedEmpty: 0, foldersNotSearched: .init(), failedFolders: [],
            unknownFolders: [], cappedFolders: [], connections: 1, elapsed: .zero)
    }

    func verifyLogin(_ credentials: AppleCredentials) async throws {
        throw ICloudError.authenticationRejected
    }

    func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis {
        MailDiagnosis(ok: false, host: "imap.mail.me.com", port: 993, authenticated: false, steps: [])
    }
}

@Suite struct MailAPITests {
    let mail: any MailConnecting = FakeMail()
    let credentials = try? AppleCredentials(appleID: "you@icloud.com", appPassword: "secret")

    @Test func readsThroughAReadSession() async throws {
        let credentials = try #require(credentials)
        let state = try await mail.withReadSession(credentials) { session in
            try await session.mailboxState(of: "INBOX")
        }
        #expect(state.uidNext == 2)
    }

    @Test func writesThroughAWriteSession() async throws {
        let credentials = try #require(credentials)
        let moved = try await mail.withWriteSession(credentials) { session in
            let message = try await session.messageRef(in: "INBOX", uid: 1)
            return try await session.move(message, to: try await session.path(of: .trash))
        }
        #expect(moved == MailMoveResult(folder: "Deleted Messages", uid: 9))
    }

    @Test func rejectedCredentialsAreOneSharedError() async throws {
        let credentials = try #require(credentials)
        await #expect(throws: ICloudError.authenticationRejected) { try await mail.verifyLogin(credentials) }
    }

    /// Mail is never permanently deleted: no write can name `\Deleted`.
    @Test func onlySeenAndFlaggedCanBeSet() {
        #expect(SettableMailFlag.allCases.map(\.rawValue) == ["\\Seen", "\\Flagged"])
        #expect(SpecialMailFolder.allCases.map(\.rawValue) == ["\\Trash", "\\Archive", "\\Drafts"])
    }

    @Test func allFoldersSearchKeepsTheApprovedLimits() {
        #expect(AllFoldersSearch.maxConnections == 10)
        #expect(AllFoldersSearch(limit: 20).timeBudget == .seconds(40))
    }
}
