import AttachmentContent
import MCPToolKit

/// The arguments of the mail tools.
enum MailParameters {
    private static let folderPath = SchemaType.string(min: 1, max: 512)
    private static let folderHelp =
        "Folder path exactly as returned by mail_list_folders, e.g. \"INBOX\" or \"Sent Messages\"."
    private static let uidHelp = "Message UID within the folder, as returned by mail_search_messages."

    static let folder = Parameter.required("folder", folderPath, folderHelp)
    static let folderOrInbox = Parameter.defaulted("folder", folderPath, "INBOX", folderHelp)
    static let uid = Parameter.required("uid", .positiveInteger, uidHelp)
    static let target: [any ToolParameter] = [folder, uid]

    // MARK: Search

    static let since = Parameter.optional("since", .day, "Received on or after this day (YYYY-MM-DD).")
    static let before = Parameter.optional("before", .day, "Received before this day (YYYY-MM-DD).")
    static let from = Parameter.optional("from", .string(min: 1, max: 256), "Match in the From header.")
    static let to = Parameter.optional("to", .string(min: 1, max: 256), "Match in the To header.")
    static let subject = Parameter.optional("subject", .string(min: 1, max: 256), "Match in the subject.")
    static let text = Parameter.optional(
        "text", .string(min: 1, max: 256), "Match anywhere in the headers or body.")
    static let unreadOnly = Parameter.optional("unreadOnly", .boolean, "Only messages not yet read.")
    static let flaggedOnly = Parameter.optional("flaggedOnly", .boolean, "Only flagged messages.")
    static let filters: [any ToolParameter] = [
        since, before, from, to, subject, text, unreadOnly, flaggedOnly,
    ]

    static let limit = Parameter.defaulted("limit", .integer(1...100), 25, "Messages per page.")
    static let offset = Parameter.defaulted("offset", .integer(0...1_000_000), 0, "Messages to skip.")

    static let folders = Parameter.optional(
        "folders", .array(of: folderPath.described(folderHelp), max: 200),
        "Only search these folders and any folders inside them (paths from mail_list_folders).")
    static let excludeFolders = Parameter.optional(
        "excludeFolders", .array(of: folderPath.described(folderHelp), max: 200),
        "Skip these folders and any folders inside them.")
    static let includeTrashAndJunk = Parameter.defaulted(
        "includeTrashAndJunk", .boolean, false, "Also search Trash and Junk.")
    static let timeBudgetSeconds = Parameter.defaulted(
        "timeBudgetSeconds", .integer(5...120), 40, "Stop searching new folders after this many seconds.")
    static let allFoldersLimit = Parameter.defaulted("limit", .integer(1...50), 25, "Messages per page.")
    static let allFoldersOffset = Parameter.defaulted("offset", .integer(0...1000), 0, "Messages to skip.")

    static let maxBodyChars = Parameter.defaulted(
        "maxBodyChars", .integer(100...200_000), 20_000, "Truncate the body after this many characters.")

    static let part = Parameter.required(
        "part", .string(pattern: #"^\d{1,4}(\.\d{1,4}){0,19}$"#),
        "The attachment's part number, e.g. \"2\" or \"1.3\", from mail_get_attachments.")
    static let maxChars = Parameter.defaulted(
        "maxChars", .integer(100...AttachmentLimits.maxCharacters), AttachmentLimits.defaultCharacters,
        "For text and PDFs: truncate the text after this many characters.")

    // MARK: Writes

    static let read = Parameter.defaulted("read", .boolean, true, "true marks read, false marks unread.")
    static let flagged = Parameter.defaulted("flagged", .boolean, true, "true flags, false clears the flag.")
    static let destination = Parameter.required(
        "to", folderPath, "Destination folder path, exactly as returned by mail_list_folders.")

    private static let email = SchemaType.email(max: 320)
    private static func recipients(_ name: String, _ what: String) -> Parameter<[String]> {
        .defaulted(name, .array(of: email, max: 50), [], "\(what) addresses, e.g. [\"alex@example.com\"].")
    }
    static let toRecipients = recipients("to", "To")
    static let ccRecipients = recipients("cc", "Cc")
    static let bccRecipients = recipients("bcc", "Bcc")
    static let draftSubject = Parameter.defaulted(
        "subject", .string(max: 998, pattern: #"^[^\r\n]*$"#, message: "Subject must be one line"), "",
        "Subject line.")
    static let body = Parameter.required(
        "body", .string(max: 100_000), "Plain text body. Saved as a draft only: it is never sent.")
    static let replyBody = Parameter.required(
        "body", .string(max: 100_000), "Your reply, above the quoted original. Never sent.")
    static let sender = Parameter.optional(
        "from", email, "From address. Defaults to the Apple ID; Mail lets the user change it.")
    static let replyAll = Parameter.defaulted(
        "replyAll", .boolean, false, "Also Cc everyone the original went to.")
    static let quoteOriginal = Parameter.defaulted(
        "quoteOriginal", .boolean, true, "Quote the original message below.")
    static let draftUID = Parameter.required(
        "uid", .positiveInteger, "UID of the draft in the Drafts folder (from mail_search_messages).")
}
