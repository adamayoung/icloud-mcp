public import ICloudContacts

extension ContactsAdvice {
    /// Next steps that name the contacts tools. Give this to the provider the tools use, so iCloud
    /// Contacts' errors point at them.
    public static let tools = ContactsAdvice(
        findContacts: "Use contacts_search_contacts to find ids.",
        checkContact: "Look for the contact with contacts_search_contacts before trying again."
    )
}
