public import ICloudMail

extension MailAdvice {
    /// Next steps that name the mail tools. Give this to the connector the tools use, so iCloud Mail's
    /// errors point at them.
    public static let tools = MailAdvice(
        listFolders: "Use mail_list_folders to see valid paths.",
        listAttachments: "Use mail_get_attachments to list them.",
        pickFolder: "Use mail_list_folders to pick one with mail_move_message instead.",
        checkMessage: "Check the message with mail_read_message before trying again.",
        checkDrafts: "Check Drafts with mail_search_messages before trying again.",
        findDraft: "Look for it there with mail_search_messages before trying again, because saving it "
            + "again would add a second copy.",
        searchOneFolder: "Narrow the filters or use mail_search_messages on those folders."
    )
}
