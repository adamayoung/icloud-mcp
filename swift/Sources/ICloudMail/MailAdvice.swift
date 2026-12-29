/// The "what to do next" sentences in this module's error messages and notes.
///
/// Mail knows what went wrong; whoever shows the message knows what its caller can do about it.
/// A layer with named operations (the MCP tools) passes its own wording, so nothing here names a
/// tool. ``plain`` is for callers with nothing to name.
public struct MailAdvice: Sendable, Equatable {
    /// After "that folder does not exist".
    public var listFolders: String
    /// After "the message has no such attachment".
    public var listAttachments: String
    /// After "this account has no Trash, Archive or Drafts folder".
    public var pickFolder: String
    /// After a change to a message that iCloud refused or did not confirm.
    public var checkMessage: String
    /// After a draft iCloud refused to save.
    public var checkDrafts: String
    /// After a draft iCloud did not confirm, which may be in the folder just named.
    public var findDraft: String
    /// After "some folders had more matches than are included".
    public var searchOneFolder: String

    public init(
        listFolders: String, listAttachments: String, pickFolder: String, checkMessage: String,
        checkDrafts: String, findDraft: String, searchOneFolder: String
    ) {
        self.listFolders = listFolders
        self.listAttachments = listAttachments
        self.pickFolder = pickFolder
        self.checkMessage = checkMessage
        self.checkDrafts = checkDrafts
        self.findDraft = findDraft
        self.searchOneFolder = searchOneFolder
    }

    public static let plain = MailAdvice(
        listFolders: "List the folders to see valid paths.",
        listAttachments: "List the message’s attachments to see its parts.",
        pickFolder: "List the folders and move the message to one of them instead.",
        checkMessage: "Read the message again before trying again.",
        checkDrafts: "Search Drafts before trying again.",
        findDraft: "Search that folder for it before trying again, because saving it again would add a "
            + "second copy.",
        searchOneFolder: "Narrow the filters or search those folders one at a time."
    )
}
