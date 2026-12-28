import Foundation
import ICloudCore

/// Turns the IMAP layer's failures into the one error type callers see.
func mappingFailures<Result>(
    _ advice: MailAdvice, _ work: () async throws -> Result
) async throws -> Result {
    do {
        return try await work()
    } catch let failure as IMAPFailure {
        throw failure.asICloudError(advice)
    }
}

/// A read-only session over one IMAP connection.
struct IMAPMailReadSession<Client: IMAPReadClient>: MailReadSession {
    let reader: MailReader<Client>
    private var advice: MailAdvice { reader.advice }

    var serverInfo: MailServerInfo {
        get async {
            let identity = await reader.client.serverIdentity()
            return MailServerInfo(
                capabilities: await reader.client.capabilities(), name: identity.name,
                vendor: identity.vendor,
                version: identity.version)
        }
    }

    func folders() async throws -> [MailFolder] {
        try await mappingFailures(advice) { try await reader.folders() }
    }

    func mailboxState(of folder: String) async throws -> MailboxState {
        try await mappingFailures(advice) { try await reader.mailboxState(of: folder) }
    }

    func search(_ search: MailSearch) async throws -> MailSearchPage {
        try await mappingFailures(advice) { try await reader.search(search) }
    }

    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
        try await mappingFailures(advice) {
            try await reader.message(in: folder, uid: uid, maxBodyCharacters: maxBodyCharacters)
        }
    }

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] {
        try await mappingFailures(advice) { try await reader.attachments(in: folder, uid: uid) }
    }

    func downloadAttachment(in folder: String, uid: UInt32, part: String, maxBytes: Int) async throws
        -> DownloadedMailAttachment
    {
        try await mappingFailures(advice) {
            try await reader.downloadAttachment(in: folder, uid: uid, part: part, maxBytes: maxBytes)
        }
    }

    func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage {
        try await mappingFailures(advice) {
            try await reader.newMessages(in: folder, uids: uids, limit: limit)
        }
    }

    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef {
        try await mappingFailures(advice) { try await reader.messageRef(in: folder, uid: uid) }
    }

    func path(of folder: SpecialMailFolder) async throws -> String {
        try await mappingFailures(advice) { try await reader.path(of: folder) }
    }

    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
        try await mappingFailures(advice) { try await reader.replySource(in: folder, uid: uid) }
    }
}

/// A session that can also make the approved changes.
struct IMAPMailWriteSession<Client: IMAPWriteClient>: MailWriteSession {
    let writer: MailWriter<Client>
    private var advice: MailAdvice { writer.reader.advice }
    private var reads: IMAPMailReadSession<Client> { IMAPMailReadSession(reader: writer.reader) }

    var serverInfo: MailServerInfo { get async { await reads.serverInfo } }
    func folders() async throws -> [MailFolder] { try await reads.folders() }
    func mailboxState(of folder: String) async throws -> MailboxState {
        try await reads.mailboxState(of: folder)
    }
    func search(_ search: MailSearch) async throws -> MailSearchPage { try await reads.search(search) }

    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
        try await reads.message(in: folder, uid: uid, maxBodyCharacters: maxBodyCharacters)
    }

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] {
        try await reads.attachments(in: folder, uid: uid)
    }

    func downloadAttachment(in folder: String, uid: UInt32, part: String, maxBytes: Int) async throws
        -> DownloadedMailAttachment
    {
        try await reads.downloadAttachment(in: folder, uid: uid, part: part, maxBytes: maxBytes)
    }

    func newMessages(in folder: String, uids: Range<UInt32>, limit: Int) async throws -> NewMailPage {
        try await reads.newMessages(in: folder, uids: uids, limit: limit)
    }

    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef {
        try await reads.messageRef(in: folder, uid: uid)
    }

    func path(of folder: SpecialMailFolder) async throws -> String { try await reads.path(of: folder) }

    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
        try await reads.replySource(in: folder, uid: uid)
    }

    func setFlag(_ flag: SettableMailFlag, on: Bool, for message: MessageRef) async throws {
        try await mappingFailures(advice) { try await writer.setFlag(flag, on: on, for: message) }
    }

    func move(_ message: MessageRef, to destination: String) async throws -> MailMoveResult {
        try await mappingFailures(advice) { try await writer.move(message, to: destination) }
    }

    func saveDraft(_ draft: MailDraft, in draftsFolder: String) async throws -> MailMoveResult {
        try await mappingFailures(advice) { try await writer.saveDraft(draft, in: draftsFolder) }
    }
}
