public import Foundation

/// The message a write acts on, as its preview shows it.
public struct MessageRef: Sendable, Equatable {
    public var folder: String
    public var uid: UInt32
    /// Binds the preview to this exact message: UIDs are only unique within one UIDVALIDITY.
    public var uidValidity: UInt32
    public var subject: String?
    public var from: [MailAddress]
    public var date: Date?
    public var seen: Bool
    public var flagged: Bool
    public var draft: Bool

    public init(
        folder: String,
        uid: UInt32,
        uidValidity: UInt32,
        subject: String? = nil,
        from: [MailAddress],
        date: Date? = nil,
        seen: Bool,
        flagged: Bool,
        draft: Bool
    ) {
        self.folder = folder
        self.uid = uid
        self.uidValidity = uidValidity
        self.subject = subject
        self.from = from
        self.date = date
        self.seen = seen
        self.flagged = flagged
        self.draft = draft
    }
}

/// The only flags a write may set or clear. There is no case for `\Deleted`, on purpose.
public enum SettableMailFlag: String, Sendable, Equatable, CaseIterable {
    case seen = "\\Seen"
    case flagged = "\\Flagged"
}

/// The folders a write looks up by their role.
public enum SpecialMailFolder: String, Sendable, Equatable, CaseIterable {
    case trash = "\\Trash"
    case archive = "\\Archive"
    case drafts = "\\Drafts"
}

/// Where a moved message or a saved draft ended up.
public struct MailMoveResult: Sendable, Equatable {
    public var folder: String
    /// The message's UID in `folder`, when iCloud reports it (UIDPLUS).
    public var uid: UInt32?

    public init(
        folder: String,
        uid: UInt32? = nil
    ) {
        self.folder = folder
        self.uid = uid
    }
}

/// A draft to save. It is only ever appended to Drafts: nothing in this module can send it.
public struct MailDraft: Sendable, Equatable {
    public var from: String
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String
    public var inReplyTo: String?
    public var references: [String]

    public init(
        from: String,
        to: [String],
        cc: [String] = [],
        bcc: [String] = [],
        subject: String,
        body: String,
        inReplyTo: String? = nil,
        references: [String] = []
    ) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// What a reply needs from the original message.
public struct MailReplySource: Sendable, Equatable {
    public var ref: MessageRef
    public var messageID: String?
    public var references: String?
    public var replyTo: [MailAddress]
    public var to: [MailAddress]
    public var cc: [MailAddress]
    public var body: String

    public init(
        ref: MessageRef,
        messageID: String? = nil,
        references: String? = nil,
        replyTo: [MailAddress],
        to: [MailAddress],
        cc: [MailAddress],
        body: String
    ) {
        self.ref = ref
        self.messageID = messageID
        self.references = references
        self.replyTo = replyTo
        self.to = to
        self.cc = cc
        self.body = body
    }
}
