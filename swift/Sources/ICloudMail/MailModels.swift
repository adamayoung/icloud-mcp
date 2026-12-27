public import Foundation

/// A mail folder, as LIST and STATUS describe it.
public struct MailFolder: Sendable, Equatable {
    /// The full path, which is what every other call takes.
    public var path: String
    public var name: String
    public var delimiter: String
    /// `\Inbox`, `\Sent`, `\Drafts`, `\Trash`, `\Junk`, `\Archive`... when the server says so.
    public var specialUse: String?
    public var subscribed: Bool
    /// False for container-only folders that hold no messages (`\Noselect`).
    public var selectable: Bool
    public var messages: Int?
    public var unseen: Int?

    public init(
        path: String,
        name: String,
        delimiter: String,
        specialUse: String? = nil,
        subscribed: Bool,
        selectable: Bool,
        messages: Int? = nil,
        unseen: Int? = nil
    ) {
        self.path = path
        self.name = name
        self.delimiter = delimiter
        self.specialUse = specialUse
        self.subscribed = subscribed
        self.selectable = selectable
        self.messages = messages
        self.unseen = unseen
    }
}

/// A name and address from a message header.
public struct MailAddress: Sendable, Hashable {
    public var name: String?
    public var address: String?

    public init(
        name: String? = nil,
        address: String? = nil
    ) {
        self.name = name
        self.address = address
    }
}

/// A message's envelope and flags. Never its body.
public struct MessageSummary: Sendable, Equatable {
    public var uid: UInt32
    public var subject: String?
    public var from: [MailAddress]
    public var to: [MailAddress]
    /// The Date header, falling back to the server's received date.
    public var date: Date?
    public var seen: Bool
    public var flagged: Bool
    public var answered: Bool
    public var hasAttachments: Bool
    public var size: Int?
    public var messageID: String?

    public init(
        uid: UInt32,
        subject: String? = nil,
        from: [MailAddress],
        to: [MailAddress],
        date: Date? = nil,
        seen: Bool,
        flagged: Bool,
        answered: Bool,
        hasAttachments: Bool,
        size: Int? = nil,
        messageID: String? = nil
    ) {
        self.uid = uid
        self.subject = subject
        self.from = from
        self.to = to
        self.date = date
        self.seen = seen
        self.flagged = flagged
        self.answered = answered
        self.hasAttachments = hasAttachments
        self.size = size
        self.messageID = messageID
    }
}

/// What to look for in one folder. Results are newest first by received date.
public struct MailSearch: Sendable, Equatable {
    public var folder: String
    public var since: Date?
    public var before: Date?
    public var from: String?
    public var to: String?
    public var subject: String?
    public var text: String?
    public var unreadOnly: Bool
    public var flaggedOnly: Bool
    public var limit: Int
    public var offset: Int

    public init(
        folder: String,
        since: Date? = nil,
        before: Date? = nil,
        from: String? = nil,
        to: String? = nil,
        subject: String? = nil,
        text: String? = nil,
        unreadOnly: Bool = false,
        flaggedOnly: Bool = false,
        limit: Int,
        offset: Int = 0
    ) {
        self.folder = folder
        self.since = since
        self.before = before
        self.from = from
        self.to = to
        self.subject = subject
        self.text = text
        self.unreadOnly = unreadOnly
        self.flaggedOnly = flaggedOnly
        self.limit = limit
        self.offset = offset
    }
}

/// One page of a folder search.
public struct MailSearchPage: Sendable, Equatable {
    public var folder: String
    public var total: Int
    public var offset: Int
    public var limit: Int
    /// Pass as `offset` to get the next page; nil when this is the last one.
    public var nextOffset: Int?
    public var messages: [MessageSummary]

    public init(
        folder: String,
        total: Int,
        offset: Int,
        limit: Int,
        nextOffset: Int? = nil,
        messages: [MessageSummary]
    ) {
        self.folder = folder
        self.total = total
        self.offset = offset
        self.limit = limit
        self.nextOffset = nextOffset
        self.messages = messages
    }
}

/// What a message's body text was made from.
public enum MailBodyFormat: String, Sendable, Equatable {
    case plain = "text/plain"
    /// Some of the text was converted from HTML.
    case html = "text/html"
    case none
}

/// One attachment part of a message, as its structure describes it.
public struct MailAttachmentInfo: Sendable, Equatable {
    /// IMAP body part number, such as "2" or "1.3".
    public var part: String
    public var filename: String?
    public var mimeType: String
    /// Encoded size on the server in bytes (base64 is about 4/3 of the decoded size).
    public var size: Int?
    public var disposition: Disposition?
    public var contentID: String?

    public enum Disposition: String, Sendable, Equatable {
        case attachment
        case inline
    }

    public init(
        part: String,
        filename: String? = nil,
        mimeType: String,
        size: Int? = nil,
        disposition: Disposition? = nil,
        contentID: String? = nil
    ) {
        self.part = part
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.disposition = disposition
        self.contentID = contentID
    }
}

/// A whole message: envelope, readable body text and its attachments.
public struct MailMessage: Sendable, Equatable {
    public var folder: String
    public var summary: MessageSummary
    public var cc: [MailAddress]
    public var bcc: [MailAddress]
    public var replyTo: [MailAddress]
    public var inReplyTo: String?
    public var bodyFormat: MailBodyFormat
    public var body: String
    /// Some of the text is missing: cut at the character limit, or the message is too big to read
    /// whole.
    public var bodyTruncated: Bool
    public var attachments: [MailAttachmentInfo]

    public init(
        folder: String,
        summary: MessageSummary,
        cc: [MailAddress],
        bcc: [MailAddress],
        replyTo: [MailAddress],
        inReplyTo: String? = nil,
        bodyFormat: MailBodyFormat,
        body: String,
        bodyTruncated: Bool,
        attachments: [MailAttachmentInfo]
    ) {
        self.folder = folder
        self.summary = summary
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.inReplyTo = inReplyTo
        self.bodyFormat = bodyFormat
        self.body = body
        self.bodyTruncated = bodyTruncated
        self.attachments = attachments
    }
}

/// One attachment's bytes, decoded from its transfer encoding. The content is untrusted sender data.
public struct DownloadedMailAttachment: Sendable, Equatable {
    public var info: MailAttachmentInfo
    public var charset: String?
    public var data: Data

    public init(
        info: MailAttachmentInfo,
        charset: String? = nil,
        data: Data
    ) {
        self.info = info
        self.charset = charset
        self.data = data
    }
}

/// A folder's UID counters, read with STATUS (the folder is not selected).
public struct MailboxState: Sendable, Equatable {
    public var path: String
    public var uidValidity: UInt32
    /// The UID the next message to arrive will get.
    public var uidNext: UInt32
    public var messages: Int?

    public init(
        path: String,
        uidValidity: UInt32,
        uidNext: UInt32,
        messages: Int? = nil
    ) {
        self.path = path
        self.uidValidity = uidValidity
        self.uidNext = uidNext
        self.messages = messages
    }
}

/// A message that arrived between two readings of a folder. Envelope and flags only.
public struct NewMailMessage: Sendable, Equatable {
    public var uid: UInt32
    public var subject: String?
    public var from: [MailAddress]
    public var date: Date?
    public var seen: Bool
    public var hasAttachments: Bool
    /// The message has a List-Id header, so it came from a mailing list.
    public var mailingList: Bool

    public init(
        uid: UInt32,
        subject: String? = nil,
        from: [MailAddress],
        date: Date? = nil,
        seen: Bool,
        hasAttachments: Bool,
        mailingList: Bool
    ) {
        self.uid = uid
        self.subject = subject
        self.from = from
        self.date = date
        self.seen = seen
        self.hasAttachments = hasAttachments
        self.mailingList = mailingList
    }
}

/// The messages in a UID range, newest first.
public struct NewMailPage: Sendable, Equatable {
    public var total: Int
    public var messages: [NewMailMessage]

    public init(
        total: Int,
        messages: [NewMailMessage]
    ) {
        self.total = total
        self.messages = messages
    }
}

/// What the IMAP server announced at login, for diagnostics.
public struct MailServerInfo: Sendable, Equatable {
    /// Such as `IMAP4rev1`, `UIDPLUS`, `MOVE`.
    public var capabilities: Set<String>
    public var name: String?
    public var vendor: String?
    public var version: String?

    public init(
        capabilities: Set<String>,
        name: String? = nil,
        vendor: String? = nil,
        version: String? = nil
    ) {
        self.capabilities = capabilities
        self.name = name
        self.vendor = vendor
        self.version = version
    }
}
