/// An Apple ID and app-specific password supplied by the caller for a single request.
///
/// Values are never persisted. Every way of turning one into text (interpolation, `print`,
/// `debugPrint`, `dump`, reflection) is redacted, and the type is not `Codable`, so an accidental
/// log line cannot leak it. Read `appPassword` only at the point you hand it to IMAP or WebDAV.
public struct AppleCredentials: Sendable {
    /// Why a pair of values cannot be credentials.
    public enum Invalid: Error, Sendable, Equatable {
        case emptyAppleID
        case emptyAppPassword
    }

    private let secret: Secret

    public init(appleID: String, appPassword: String) throws(Invalid) {
        guard !appleID.isEmpty else { throw .emptyAppleID }
        guard !appPassword.isEmpty else { throw .emptyAppPassword }
        secret = Secret(appleID: appleID, appPassword: appPassword)
    }

    /// The Apple ID (usually an email address). Personal data: never log it.
    public var appleID: String { secret.appleID }

    /// The app-specific password. Never log, store or return this.
    public var appPassword: String { secret.appPassword }

    /// Kept in a class so reflection of the struct finds no stored strings to print.
    private final class Secret: Sendable, CustomReflectable {
        let appleID: String
        let appPassword: String

        init(appleID: String, appPassword: String) {
            self.appleID = appleID
            self.appPassword = appPassword
        }

        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
    }
}

extension AppleCredentials: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "AppleCredentials([REDACTED])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
