public import Foundation

/// Confirm tokens for one request's Apple ID.
///
/// A write tool called without a token returns a preview and a token from `issue`. Called again with
/// it, `check` proves the caller saw that preview for that action, and `consume` makes it work once.
public protocol WriteConfirmations: Sendable {
    /// - Parameter binding: A hash of the tool, its arguments and the preview.
    func issue(tool: String, binding: String) throws -> IssuedConfirmation

    /// What a token was issued for. Throws when it is forged, for another tool or account, or expired.
    func check(tool: String, token: String) throws(ConfirmRefusal) -> ConfirmClaim

    /// False when the token was already used, or is being used by another call right now.
    func consume(_ claim: ConfirmClaim) -> Bool
}

public struct IssuedConfirmation: Sendable, Equatable {
    public var confirmToken: String
    public var expiresAt: Date

    public init(confirmToken: String, expiresAt: Date) {
        self.confirmToken = confirmToken
        self.expiresAt = expiresAt
    }
}

/// What a valid confirm token says.
public struct ConfirmClaim: Sendable, Equatable {
    public var binding: String
    /// Single-use id.
    public var id: String
    public var expiresAt: Date

    public init(binding: String, id: String, expiresAt: Date) {
        self.binding = binding
        self.id = id
        self.expiresAt = expiresAt
    }
}

/// Why a confirm token was refused.
public enum ConfirmRefusal: Error, Sendable, Equatable {
    case invalid
    case expired
    case used
}
