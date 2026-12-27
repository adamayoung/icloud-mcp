public import Foundation

/// A confirm token handed out with a preview.
public struct IssuedConfirmation: Sendable, Equatable {
    public var confirmToken: String
    public var expiresAt: Date

    public init(confirmToken: String, expiresAt: Date) {
        self.confirmToken = confirmToken
        self.expiresAt = expiresAt
    }
}

/// What a checked confirm token was issued for.
public struct ConfirmClaim: Sendable, Equatable {
    /// Hash of the tool, its arguments and the preview the token was issued with.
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

/// Why a confirm token was refused. Each maps to a message telling the model to preview again.
public enum ConfirmRefusal: Error, Sendable, Equatable {
    case invalid, expired, used
}

/// Confirm tokens for the current request's Apple ID. A write tool called without a token returns
/// a preview plus a token from `issue`; called again with it, `check` proves the caller saw that
/// exact preview for this exact action, and `consume` makes the token single-use.
public protocol WriteConfirmations: Sendable {
    func issue(tool: String, binding: String) throws -> IssuedConfirmation
    func check(tool: String, token: String) throws(ConfirmRefusal) -> ConfirmClaim
    /// False if the token was already used (or is being used by a concurrent call).
    func consume(_ claim: ConfirmClaim) -> Bool
}
