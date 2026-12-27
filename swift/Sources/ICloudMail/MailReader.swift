import Charsets
import Foundation
import ICloudCore
import Synchronization

/// The read operations, written against ``IMAPReadClient``. Mailboxes are only ever opened with
/// EXAMINE here, and bodies are fetched with BODY.PEEK, so nothing can set `\Seen`.
final class MailReader<Client: IMAPReadClient>: Sendable {
    let client: Client
    let text: MailText
    /// The mailbox the connection has open and how, so the same one is not opened twice in a row.
    private let open = Mutex<(path: String, writable: Bool)?>(nil)

    init(client: Client, text: MailText) {
        self.client = client
        self.text = text
    }

    // MARK: Limits

    /// Largest plain-text part downloaded, and the most HTML converted, for one message body.
    static var maxBodyPartBytes: Int { 2 * 1024 * 1024 }
    /// Most downloaded for one message body, all its parts together. HTML may use all of it: the
    /// bulk of a huge HTML mail is styles and embedded images, dropped before converting it.
    static var maxBodyBytes: Int { 10 * 1024 * 1024 }
    /// Most matches a search reads the received date of to put them in order.
    static var maxDateSorted: Int { 5000 }
    /// Most UIDs named in one FETCH, to keep the command line short.
    static var fetchChunk: Int { 500 }
    /// The most base64 grows data in mail: 4 characters for 3 bytes, plus a CRLF per line. Lines
    /// are usually 76 characters (1.368); this allows for senders that wrap at 60 (1.378).
    static var maxBase64Ratio: Double { 62.0 / 45.0 }

    // MARK: Mailboxes

    /// Opens `path` read-only unless it is already open that way.
    func examine(_ path: String) async throws {
        if let current = open.withLock({ $0 }), current.path == path, !current.writable { return }
        open.withLock { $0 = nil }
        try await client.examine(path)
        open.withLock { $0 = (path, false) }
    }

    /// Records what a write session opened, or that nothing is known to be open any more.
    func noteOpen(_ path: String?, writable: Bool) {
        open.withLock { $0 = path.map { ($0, writable) } }
    }

    var isOpenForWriting: (path: String, writable: Bool)? { open.withLock { $0 } }

    // MARK: Folders

    func folders() async throws -> [MailFolder] {
        try await client.list(counts: true)
            .map { folder in
                MailFolder(
                    path: folder.path,
                    name: folder.delimiter.isEmpty
                        ? folder.path
                        : String(
                            folder.path.split(separator: folder.delimiter).last ?? Substring(folder.path)),
                    delimiter: folder.delimiter, specialUse: folder.specialUse,
                    subscribed: folder.subscribed, selectable: folder.selectable,
                    messages: folder.messages, unseen: folder.unseen)
            }
            .sorted { pathPrecedes($0.path, $1.path) }
    }

    func mailboxState(of path: String) async throws -> MailboxState {
        let missing = ICloudError.notFound(
            "Folder \"\(path)\" does not exist or has no UIDs. Use mail_list_folders to see valid paths.")
        let status: IMAPStatus?
        do {
            status = try await client.status(of: path)
        } catch IMAPFailure.noSuchMailbox {
            throw missing
        }
        guard let status, let uidNext = status.uidNext, let uidValidity = status.uidValidity else {
            // A refused STATUS is iCloud's answer for a folder that is missing or only holds other
            // folders. For one that exists and holds mail it is a failure, not a wrong path.
            let folder = try await client.list(counts: false).first { $0.path == path }
            if folder?.selectable == true { throw ICloudError.unavailable(.init(code: "STATUS_FAILED")) }
            throw missing
        }
        return MailboxState(path: path, uidValidity: uidValidity, uidNext: uidNext, messages: status.messages)
    }

    // MARK: Search

    /// UIDs matching `query` in the open mailbox. A refused search is an error, never "no messages".
    func searchUIDs(_ query: IMAPSearchQuery) async throws -> [UInt32] {
        do {
            return try await client.search(query)
        } catch IMAPFailure.refused {
            throw ICloudError.unavailable(.init(code: "SEARCH_REFUSED"))
        }
    }

    /// FETCH in chunks, so no command line names more than ``fetchChunk`` UIDs.
    func fetch(_ uids: [UInt32], _ items: IMAPFetchItems, headers: [String] = []) async throws
        -> [IMAPMessage]
    {
        var messages: [IMAPMessage] = []
        var rest = uids[...]
        while !rest.isEmpty {
            let chunk = Array(rest.prefix(Self.fetchChunk))
            rest = rest.dropFirst(chunk.count)
            messages += try await client.fetch(uids: chunk, items: items, headers: headers)
        }
        return messages
    }

    /// Orders matching UIDs newest first by received date (INTERNALDATE). UID order alone is wrong
    /// for filed mail: a folder's UIDs follow the order messages were moved into it, not when they
    /// arrived. Past ``maxDateSorted`` matches it falls back to UID order rather than read every date.
    private func newestFirst(_ found: [UInt32]) async throws -> [UInt32] {
        let byUID = found.sorted(by: >)
        guard byUID.count >= 2, byUID.count <= Self.maxDateSorted else { return byUID }
        var received: [UInt32: Date] = [:]
        for message in try await fetch(byUID, .internalDate) {
            if let date = message.internalDate { received[message.uid] = date }
        }
        // A message without a date sorts as the oldest; ties keep UID order.
        return byUID.sorted { a, b in
            let (ta, tb) = (received[a] ?? .distantPast, received[b] ?? .distantPast)
            return ta == tb ? a > b : ta > tb
        }
    }

    func search(_ search: MailSearch) async throws -> MailSearchPage {
        try await examine(search.folder)
        let uids = try await newestFirst(try await searchUIDs(IMAPSearchQuery(search)))
        let page = Array(uids.dropFirst(search.offset).prefix(search.limit))
        var messages: [MessageSummary] = []
        if !page.isEmpty {
            let order = Dictionary(uniqueKeysWithValues: page.enumerated().map { ($1, $0) })
            messages = try await fetch(page, .summary)
                .map(Self.summary)
                .sorted { (order[$0.uid] ?? 0) < (order[$1.uid] ?? 0) }
        }
        let end = search.offset + page.count
        return MailSearchPage(
            folder: search.folder, total: uids.count, offset: search.offset, limit: search.limit,
            nextOffset: end < uids.count ? end : nil, messages: messages)
    }

    // MARK: Messages

    private func fetchOne(_ folder: String, _ uid: UInt32, _ items: IMAPFetchItems, headers: [String] = [])
        async throws -> IMAPMessage
    {
        try await examine(folder)
        guard
            let message = try await client.fetch(uids: [uid], items: items, headers: headers).first(where: {
                $0.uid == uid
            })
        else { throw ICloudError.notFound("No message with UID \(uid) in \"\(folder)\"") }
        return message
    }

    func message(in folder: String, uid: UInt32, maxBodyCharacters: Int) async throws -> MailMessage {
        let fetched = try await fetchOne(folder, uid, .summary)
        let layout = MessageLayout(fetched.structure)
        let read = try await body(uid: uid, sections: layout.body, maxCharacters: maxBodyCharacters)
        let cut = read.body.truncated(toUTF16: maxBodyCharacters)
        return MailMessage(
            folder: folder, summary: Self.summary(fetched), cc: fetched.envelope.cc,
            bcc: fetched.envelope.bcc,
            replyTo: fetched.envelope.replyTo, inReplyTo: fetched.envelope.inReplyTo, bodyFormat: read.format,
            body: cut.text, bodyTruncated: cut.truncated || read.incomplete,
            attachments: layout.attachments.map(\.info))
    }

    /// The body as text: each section's plain rendering, or its HTML converted to text when there
    /// is no plain one or it is blank. `incomplete` says text was left out because of the size
    /// limits. Stops once there is more than `maxCharacters`, since the caller cuts it there.
    private func body(uid: UInt32, sections: [BodySection], maxCharacters: Int) async throws -> (
        format: MailBodyFormat, body: String, incomplete: Bool
    ) {
        var budget = Self.maxBodyBytes
        // Converting HTML is slow enough to hold up other requests, so all parts share one allowance.
        var markup = Self.maxBodyPartBytes
        var incomplete = false

        func read(_ parts: [TextPart]) async throws -> String {
            var texts: [String] = []
            var length = 0
            for part in parts {
                if length > maxCharacters { break }
                if budget <= 0 {
                    incomplete = true
                    break
                }
                let html = part.kind == .html
                let raw = try await downloadText(
                    uid: uid, part: part, maxBytes: html ? budget : min(budget, Self.maxBodyPartBytes))
                budget -= raw.bytes
                if raw.cut { incomplete = true }
                var source = raw.text
                if html {
                    if source.utf16.count > markup {
                        let kept = text.strippingHiddenMarkup(source).truncated(toUTF16: markup)
                        source = kept.text
                        if kept.truncated { incomplete = true }
                    }
                    markup -= source.utf16.count
                }
                let readable = html ? text.fromHTML(source) : text.tidy(source)
                if readable.isEmpty { continue }
                texts.append(readable)
                length += readable.utf16.count
            }
            return texts.joined(separator: "\n\n")
        }

        var texts: [String] = []
        var length = 0
        var usedHTML = false
        for section in sections {
            if length > maxCharacters { break }
            var readable = try await read(section.plain)
            if readable.isEmpty, !section.html.isEmpty {
                usedHTML = true
                readable = try await read(section.html)
            }
            if readable.isEmpty { continue }
            texts.append(readable)
            length += readable.utf16.count
        }
        let format: MailBodyFormat = sections.isEmpty ? .none : usedHTML ? .html : .plain
        return (format, texts.joined(separator: "\n\n"), incomplete)
    }

    /// Up to `maxBytes` of one text part, decoded from its transfer encoding and charset. `cut`
    /// says the part was longer than that.
    private func downloadText(uid: UInt32, part: TextPart, maxBytes: Int) async throws -> (
        text: String, bytes: Int, cut: Bool
    ) {
        // One byte over the limit, to tell a part that just fits from one that was cut.
        let asked = maxBytes + 1
        guard let stored = try await client.fetchPart(uid: uid, part: part.part, maxBytes: asked) else {
            return ("", 0, false)
        }
        let decoded = MIMEDecoding.transferDecoded(stored, encoding: part.encoding)
        // Cut on the wire (the stored size says there was more) or after decoding.
        let cut =
            decoded.count > maxBytes || (stored.count >= asked && (part.size ?? stored.count) > maxBytes)
        var string = TextDecoder.decode(decoded.prefix(maxBytes), charset: part.charset)
        if part.flowed { string = MIMEDecoding.unflowed(string, delSp: part.delSp) }
        return (string, decoded.count, cut)
    }

    func attachments(in folder: String, uid: UInt32) async throws -> [MailAttachmentInfo] {
        MessageLayout(try await fetchOne(folder, uid, .bodyStructure).structure).attachments.map(\.info)
    }

    func downloadAttachment(in folder: String, uid: UInt32, part: String, maxBytes: Int) async throws
        -> DownloadedMailAttachment
    {
        let layout = MessageLayout(try await fetchOne(folder, uid, .bodyStructure).structure)
        guard let attachment = layout.attachments.first(where: { $0.info.part == part }) else {
            throw ICloudError.notFound(
                "Message \(uid) has no attachment with part \"\(part)\". Use mail_get_attachments to list them."
            )
        }
        // The structure gives the encoded size. Only refuse on it when the attachment must be over
        // the limit; the exact check is on the decoded bytes below.
        let encodedLimit = Int((Double(maxBytes) * Self.maxBase64Ratio).rounded(.up))
        if let size = attachment.info.size, size > encodedLimit {
            throw Self.tooLarge(Int(Double(size) / Self.maxBase64Ratio), limit: maxBytes)
        }
        guard let stored = try await client.fetchPart(uid: uid, part: part, maxBytes: encodedLimit + 1) else {
            throw ICloudError.notFound("Part \"\(part)\" of message \(uid) could not be downloaded.")
        }
        // Text attachments stay bytes: the caller decodes them with their charset.
        let data = MIMEDecoding.transferDecoded(stored, encoding: attachment.encoding)
        if data.count > maxBytes || stored.count > encodedLimit {
            throw Self.tooLarge(max(data.count, maxBytes + 1), limit: maxBytes)
        }
        return DownloadedMailAttachment(info: attachment.info, charset: attachment.charset, data: data)
    }

    static func tooLarge(_ bytes: Int, limit: Int) -> ICloudError {
        .limitExceeded(
            "The attachment is at least \(formatBytes(bytes)), over the \(formatBytes(limit)) limit, so it "
                + "was not downloaded.")
    }

    static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }
    /// Messages with `uids.lowerBound <= uid < uids.upperBound` (UIDs that arrived between two
    /// `uidNext` readings), newest first, at most `limit`. Envelope and flags only, never bodies.
    func newMessages(in folder: String, uids range: Range<UInt32>, limit: Int) async throws -> NewMailPage {
        guard !range.isEmpty else { return NewMailPage(total: 0, messages: []) }
        try await examine(folder)
        let found = try await searchUIDs(IMAPSearchQuery(uids: range.lowerBound...(range.upperBound - 1)))
        // `n:m` can match the highest UID even when it is outside the range, so filter again.
        let uids = found.filter(range.contains).sorted(by: >)
        let page = Array(uids.prefix(limit))
        guard !page.isEmpty else { return NewMailPage(total: uids.count, messages: []) }
        let messages = try await fetch(page, .summary, headers: ["List-Id"])
            .map { message in
                let summary = Self.summary(message)
                return NewMailMessage(
                    uid: summary.uid, subject: summary.subject, from: summary.from, date: summary.date,
                    seen: summary.seen, hasAttachments: summary.hasAttachments,
                    mailingList: Self.header("list-id", in: message.headers) != nil)
            }
            .sorted { $0.uid > $1.uid }
        return NewMailPage(total: uids.count, messages: messages)
    }

    // MARK: For writes

    func messageRef(in folder: String, uid: UInt32) async throws -> MessageRef {
        let state = try await mailboxState(of: folder)
        let message = try await fetchOne(folder, uid, .summary)
        let summary = Self.summary(message)
        return MessageRef(
            folder: folder, uid: uid, uidValidity: state.uidValidity, subject: summary.subject,
            from: summary.from, date: summary.date, seen: summary.seen, flagged: summary.flagged,
            draft: message.flags.contains { $0.lowercased() == "\\draft" })
    }

    /// iCloud's names, for when LIST does not mark special use.
    private static func fallbackNames(_ folder: SpecialMailFolder) -> [String] {
        switch folder {
        case .trash: ["Deleted Messages", "Trash"]
        case .archive: ["Archive"]
        case .drafts: ["Drafts"]
        }
    }

    func path(of special: SpecialMailFolder) async throws -> String {
        let folders = try await client.list(counts: false)
        if let marked = folders.first(where: { $0.specialUse == special.rawValue }) { return marked.path }
        for name in Self.fallbackNames(special) where folders.contains(where: { $0.path == name }) {
            return name
        }
        throw ICloudError.refused(
            "This account has no \(special.rawValue.dropFirst()) folder. Use mail_list_folders to pick one "
                + "with mail_move_message instead.")
    }

    /// Most of the original quoted in a reply.
    static var quoteMaxCharacters: Int { 10_000 }

    func replySource(in folder: String, uid: UInt32) async throws -> MailReplySource {
        let ref = try await messageRef(in: folder, uid: uid)
        let full = try await message(in: folder, uid: uid, maxBodyCharacters: Self.quoteMaxCharacters)
        let headers =
            try await client.fetch(uids: [uid], items: [], headers: ["References"]).first?.headers ?? ""
        let references = Self.header("references", in: headers)
        return MailReplySource(
            ref: ref, messageID: full.summary.messageID,
            references: references?.isEmpty == false ? references : nil,
            replyTo: full.replyTo, to: full.summary.to, cc: full.cc, body: full.body)
    }

    // MARK: Mapping

    /// The value of one header field in a raw header block, unfolded to one line.
    static func header(_ name: String, in block: String) -> String? {
        var value: String?
        for line in block.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n") {
            if let current = value {
                // A folded line continues the field we are in; anything else ends it.
                guard line.first == " " || line.first == "\t" else { break }
                value = current + " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name {
                value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return value?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func summary(_ message: IMAPMessage) -> MessageSummary {
        func has(_ flag: String) -> Bool { message.flags.contains { $0.lowercased() == flag } }
        return MessageSummary(
            uid: message.uid, subject: message.envelope.subject, from: message.envelope.from,
            to: message.envelope.to, date: message.envelope.date ?? message.internalDate, seen: has("\\seen"),
            flagged: has("\\flagged"), answered: has("\\answered"),
            hasAttachments: !MessageLayout(message.structure).attachments.isEmpty, size: message.size,
            messageID: message.envelope.messageID)
    }
}

extension IMAPSearchQuery {
    /// The IMAP SEARCH for a tool's criteria. No filters at all means every message.
    init(_ search: MailSearch) {
        self.init(
            since: search.since, before: search.before, from: search.from, to: search.to,
            subject: search.subject, text: search.text, unseen: search.unreadOnly, flagged: search.flaggedOnly
        )
    }
}
