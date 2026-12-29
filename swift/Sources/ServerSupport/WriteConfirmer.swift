import Crypto
public import Foundation

/// Issues and checks confirm tokens for write tools, without storing anything but the ids of
/// tokens already used.
///
/// A token is an AES-256-GCM envelope (the same `TokenSealer` OAuth uses) under a key derived
/// from `OAUTH_TOKEN_KEY` with HKDF, so it can't be confused with an OAuth token even though the
/// root key is shared. Without OAuth (Basic auth only, local dev) the key is random per process:
/// tokens then die with a restart, which only means previewing again.
///
/// The token holds a hash of the arguments and preview, never the arguments themselves, so it
/// stays small and holds no mail content or Apple ID. Key, payload and account fingerprint are
/// those of the TypeScript `WriteConfirmer`, so a preview made by one server commits on the other.
public struct WriteConfirmer: Sendable {
    /// How long a preview's confirm token stays valid.
    public static let defaultLifetime: Duration = .seconds(600)

    private let sealer: TokenSealer
    private let used: UsedTokens
    private let now: @Sendable () -> Date
    private let lifetimeMilliseconds: Int64

    /// - Parameter rootKey: the OAuth token key, or nil for a key that lasts as long as the process.
    public init(
        rootKey: Data? = nil,
        lifetime: Duration = WriteConfirmer.defaultLifetime,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws(TokenSealer.KeyError) {
        let key: SymmetricKey
        if let rootKey {
            key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: rootKey),
                salt: Data(),
                info: Data("icloud-mcp/write-confirm/v1".utf8),
                outputByteCount: 32
            )
        } else {
            key = SymmetricKey(size: .bits256)
        }
        sealer = try TokenSealer(key: key.withUnsafeBytes { Data($0) })
        self.now = now
        used = UsedTokens(now: now)
        lifetimeMilliseconds =
            lifetime.components.seconds * 1000 + lifetime.components.attoseconds / 1_000_000_000_000_000
    }

    /// Confirm tokens bound to one request's Apple ID.
    public func forAccount(_ appleID: String) -> some WriteConfirmations {
        let typed = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return AccountConfirmations(confirmer: self, account: TokenHash.fingerprint("account:\(typed)"))
    }

    private struct Payload: Codable {
        var v: Int
        /// Tool name.
        var t: String
        /// Account fingerprint: a token can't be used by another Apple ID.
        var a: String
        /// Binding hash (tool + arguments + preview).
        var h: String
        /// Expiry, in milliseconds since 1970.
        var exp: Int64
        var jti: String
    }

    private struct AccountConfirmations: WriteConfirmations {
        let confirmer: WriteConfirmer
        let account: String

        func issue(tool: String, binding: String) throws -> IssuedConfirmation {
            let exp = milliseconds(confirmer.now()) + confirmer.lifetimeMilliseconds
            let payload = Payload(v: 1, t: tool, a: account, h: binding, exp: exp, jti: TokenHash.randomID())
            return IssuedConfirmation(
                confirmToken: try confirmer.sealer.seal(.confirm, payload),
                expiresAt: date(exp)
            )
        }

        func check(tool: String, token: String) throws(ConfirmRefusal) -> ConfirmClaim {
            guard
                let payload = confirmer.sealer.open(.confirm, token, as: Payload.self),
                payload.v == 1, payload.t == tool, payload.a == account
            else { throw .invalid }
            guard payload.exp > milliseconds(confirmer.now()) else { throw .expired }
            return ConfirmClaim(binding: payload.h, id: payload.jti, expiresAt: date(payload.exp))
        }

        func consume(_ claim: ConfirmClaim) -> Bool {
            confirmer.used.consume(claim.id, expiresAt: claim.expiresAt)
        }

        private func milliseconds(_ date: Date) -> Int64 {
            Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        }

        private func date(_ milliseconds: Int64) -> Date {
            Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        }
    }
}

extension WriteConfirmer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "[WriteConfirmer]" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
