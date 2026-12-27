/// Shared by every iCloud module: credentials that redact themselves, the error types, and the
/// rule that pins every credentialed request to `*.icloud.com`.
public enum ICloudCoreModule {
    /// The target's name, as the package declares it.
    public static let name = "ICloudCore"
}
