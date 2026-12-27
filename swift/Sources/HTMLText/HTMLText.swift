/// Turns HTML into readable plain text. Shared because both mail bodies and HTML attachments need
/// it, and the iCloud modules may not import each other.
public enum HTMLTextModule {
    /// The target's name, as the package declares it.
    public static let name = "HTMLText"
}
