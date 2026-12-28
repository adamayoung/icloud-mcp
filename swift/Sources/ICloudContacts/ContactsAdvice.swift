/// The "what to do next" sentences in this module's error messages.
///
/// Contacts knows what went wrong; whoever shows the message knows what its caller can do about it.
/// A layer with named operations (the MCP tools) passes its own wording, so nothing here names a
/// tool. ``plain`` is for callers with nothing to name.
public struct ContactsAdvice: Sendable, Equatable {
    /// After "no contact with this id".
    public var findContacts: String
    /// After a write iCloud did not confirm.
    public var checkContact: String

    public init(findContacts: String, checkContact: String) {
        self.findContacts = findContacts
        self.checkContact = checkContact
    }

    public static let plain = ContactsAdvice(
        findContacts: "Search the contacts to find ids.",
        checkContact: "Search for the contact before trying again."
    )
}
