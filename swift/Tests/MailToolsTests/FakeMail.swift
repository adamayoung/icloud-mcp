import Foundation
import ICloudCore
import ICloudMail
import Synchronization

/// An in-memory mailbox behind the public mail API, recording every change asked of it.
final class FakeMail: MailConnecting, MailWriteSession {
    struct Stored: Sendable {
        var summary: MessageSummary
        var body = "Original text"
        var draft = false
        var cc: [MailAddress] = []
    }

    struct State: Sendable {
        var mail: [String: [Stored]] = [
            "INBOX": [
                Stored(
                    summary: MessageSummary(
                        uid: 7, subject: "Lunch?",
                        from: [MailAddress(name: "Ada Example", address: "ada@example.com")],
                        to: [MailAddress(name: nil, address: "me@icloud.com")],
                        date: Date(timeIntervalSince1970: 1_796_119_200), seen: false, flagged: false,
                        answered: false, hasAttachments: false, size: 1200, messageID: "<lunch@example.com>"),
                    cc: [MailAddress(name: nil, address: "sam@example.com")])
            ],
            "Archive": [], "Deleted Messages": [], "Drafts": [],
        ]
        var changes: [String] = []
        var sessions = 0
        var failure: ICloudError?
        var nextUID: UInt32 = 100
        var attachments: [String: Data] = [:]
        var uidValidity: UInt32 = 5
        /// What saving a draft fails with.
        var saveFailure: ICloudError?
        var searches: [MailSearch] = []
        var allFolderSearches: [AllFoldersSearch] = []
    }

    let state = Mutex(State())
    var changes: [String] { state.withLock { $0.changes } }

    private func check() throws {
        if let failure = state.withLock({ $0.failure }) { throw failure }
    }

    func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result {
        try check()
        state.withLock { $0.sessions += 1 }
        return try await work(self)
    }

    func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result {
        try check()
        state.withLock { $0.sessions += 1 }
        return try await work(self)
    }

    func searchAllFolders(_ search: AllFoldersSearch, credentials: AppleCredentials) async throws
        -> AllFoldersSearchResult
    {
        try check()
        let hits = state.withLock { state in
            state.allFolderSearches.append(search)
            return state.mail.flatMap { folder, mail in
                mail.map { FolderMessage(folder: folder, summary: $0.summary) }
            }
        }
        return AllFoldersSearchResult(
            total: hits.count, offset: search.offset, limit: search.limit, nextOffset: nil, messages: hits,
            complete: true, foldersSearched: 4, foldersSkippedEmpty: 0, foldersNotSearched: .init(),
            failedFolders: [],
            unknownFolders: [], cappedFolders: [], connections: 1, elapsed: .milliseconds(12), note: nil)
    }

    func verifyLogin(_ credentials: AppleCredentials) async throws { try check() }

    func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis {
        MailDiagnosis(ok: true, host: "imap.mail.me.com", port: 993, authenticated: true, steps: [])
    }

    // MARK: Session

    var serverInfo: MailServerInfo { MailServerInfo(capabilities: ["IMAP4REV1", "UIDPLUS"]) }

    func folders() async throws -> [MailFolder] {
        state.withLock { state in
            state.mail.keys.sorted().map { path in
                MailFolder(
                    path: path, name: path, delimiter: "/", specialUse: path == "INBOX" ? "\\Inbox" : nil,
                    subscribed: true, selectable: true, messages: state.mail[path]?.count,
                    unseen: state.mail[path]?.filter { !$0.summary.seen }.count)
            }
        }
    }

    private func mail(in folder: String) throws -> [Stored] {
        guard let mail = state.withLock({ $0.mail[folder] }) else {
            throw ICloudError.notFound(
                "That folder does not exist. Use mail_list_folders to see valid paths.")
        }
        return mail
    }

    private func stored(_ folder: String, _ uid: UInt32) throws -> Stored {
        guard let found = try mail(in: folder).first(where: { $0.summary.uid == uid }) else {
            throw ICloudError.notFound("No message with UID \(uid) in \"\(folder)\"")
        }
        return found
    }

    func mailboxState(of folder: String) async throws -> MailboxState {
        MailboxState(
            path: folder, uidValidity: state.withLock { $0.uidValidity }, uidNext: 200,
            messages: try mail(in: folder).count)
    }

    func search(_ search: MailSearch) async throws -> MailSearchPage {
        state.withLock { $0.searches.append(search) }
        let found = try mail(in: search.folder)
            .filter { !search.unreadOnly || !$0.summary.seen }
            .sorted { $0.summary.uid > $1.summary.uid }
        let page = found.dropFirst(search.offset).prefix(search.limit)
        let end = search.offset + page.count
        return MailSearchPage(
            folder: search.folder, total: found.count, offset: search.offset, limit: search.limit,
            nextOffset: end < found.count ? end : nil, messages: page.map(\.summary))
    }

    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
        let found = try stored(folder, uid)
        return MailMessage(
            folder: folder, summary: found.summary, cc: found.cc, bcc: [], replyTo: [], inReplyTo: nil,
            bodyFormat: .plain, body: String(found.body.prefix(maxBodyCharacters)),
            bodyTruncated: found.body.count > maxBodyCharacters, attachments: [])
    }

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] {
        _ = try stored(folder, uid)
        return [
            MailAttachmentInfo(
                part: "2", filename: "menu.pdf", mimeType: "application/pdf", size: 2048,
                disposition: .attachment,
                contentID: nil)
        ]
    }

    func downloadAttachment(in folder: String, uid: UInt32, part: String, maxBytes: Int) async throws
        -> DownloadedMailAttachment
    {
        _ = try stored(folder, uid)
        guard let data = state.withLock({ $0.attachments[part] }) else {
            throw ICloudError.notFound(
                "Message \(uid) has no attachment with part \"\(part)\". Use mail_get_attachments to list them."
            )
        }
        return DownloadedMailAttachment(
            info: MailAttachmentInfo(
                part: part, filename: "notes.txt", mimeType: "text/plain", size: data.count,
                disposition: .attachment,
                contentID: nil),
            charset: "iso-8859-1", data: data)
    }

    func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage {
        NewMailPage(total: 0, messages: [])
    }

    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef {
        let found = try stored(folder, uid)
        return MessageRef(
            folder: folder, uid: uid, uidValidity: state.withLock { $0.uidValidity },
            subject: found.summary.subject,
            from: found.summary.from,
            date: found.summary.date, seen: found.summary.seen, flagged: found.summary.flagged,
            draft: found.draft)
    }

    func path(of folder: SpecialMailFolder) async throws -> String {
        switch folder {
        case .trash: "Deleted Messages"
        case .archive: "Archive"
        case .drafts: "Drafts"
        }
    }

    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
        let found = try stored(folder, uid)
        return MailReplySource(
            ref: try await messageRef(in: folder, uid: uid), messageID: found.summary.messageID,
            references: "<first@example.com>", replyTo: [], to: found.summary.to, cc: found.cc,
            body: found.body)
    }

    func setFlag(_ flag: SettableMailFlag, on: Bool, for message: MessageRef) async throws {
        state.withLock { state in
            state.changes.append("flag \(flag.rawValue) \(on) \(message.folder)/\(message.uid)")
            guard let index = state.mail[message.folder]?.firstIndex(where: { $0.summary.uid == message.uid })
            else { return }
            if flag == .seen {
                state.mail[message.folder]?[index].summary.seen = on
            } else {
                state.mail[message.folder]?[index].summary.flagged = on
            }
        }
    }

    func move(_ message: MessageRef, to destination: String) async throws -> MailMoveResult {
        state.withLock { state in
            state.changes.append("move \(message.folder)/\(message.uid) \(destination)")
            state.nextUID += 1
            if var moved = state.mail[message.folder]?.first(where: { $0.summary.uid == message.uid }) {
                state.mail[message.folder]?.removeAll { $0.summary.uid == message.uid }
                moved.summary.uid = state.nextUID
                state.mail[destination, default: []].append(moved)
            }
            return MailMoveResult(folder: destination, uid: state.nextUID)
        }
    }

    func saveDraft(_ draft: MailDraft, in draftsFolder: String) async throws -> MailMoveResult {
        try state.withLock { state in
            if let failure = state.saveFailure { throw failure }
            state.changes.append("draft \(draftsFolder) to=\(draft.to.joined(separator: ","))")
            state.nextUID += 1
            return MailMoveResult(folder: draftsFolder, uid: state.nextUID)
        }
    }
}
