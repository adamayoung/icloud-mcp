import Crypto
public import Foundation

/// What a sealed token is for. It is bound into the AES-GCM additional data, so a token of one
/// kind can never be opened as another (a refresh token can't be replayed as an access token).
public enum TokenKind: String, Sendable, CaseIterable {
    case client, request, code, access, refresh, confirm
}

/// Seals small JSON payloads into opaque, tamper-proof tokens with AES-256-GCM.
///
/// This is what lets the OAuth server stay stateless: client registrations, authorization codes
/// and tokens carry their own data (including the caller's Apple credentials) encrypted under one
/// server key, instead of living in a database. Anyone without the key sees random bytes.
///
/// Layout (base64url): version (1) | IV (12) | GCM tag (16) | ciphertext. It is the layout of the
/// TypeScript `TokenSealer`, byte for byte, so each server opens the other's tokens and a sign-in
/// survives the switch from one to the other.
public struct TokenSealer: Sendable {
    public enum KeyError: Error, Sendable, Equatable {
        /// The key is not 32 bytes.
        case wrongLength
    }

    private static let version: UInt8 = 1
    private static let ivBytes = 12
    private static let tagBytes = 16
    /// Longest token read. Longer text is refused before any decoding.
    private static let maxTokenLength = 8192

    private let key: SymmetricKey

    public init(key: Data) throws(KeyError) {
        guard key.count == 32 else { throw .wrongLength }
        self.key = SymmetricKey(data: key)
    }

    /// Seals the JSON form of `payload`. Optional properties that are nil are left out, which the
    /// TypeScript server needs: it refuses a `null` where it expects text.
    public func seal(_ kind: TokenKind, _ payload: some Encodable) throws -> String {
        try seal(kind, json: JSONEncoder().encode(payload))
    }

    /// Seals JSON text that is already encoded.
    public func seal(_ kind: TokenKind, json: Data) throws -> String {
        let box = try AES.GCM.seal(json, using: key, nonce: AES.GCM.Nonce(), authenticating: Self.aad(kind))
        var raw = Data([Self.version])
        raw.append(contentsOf: box.nonce)
        raw.append(box.tag)
        raw.append(box.ciphertext)
        return Base64URL.encode(raw)
    }

    /// The JSON text inside `token`, or nil if the token is malformed, forged, or of another kind.
    public func open(_ kind: TokenKind, _ token: String) -> Data? {
        guard !token.isEmpty, token.utf8.count <= Self.maxTokenLength, let raw = Base64URL.decode(token)
        else { return nil }
        let header = 1 + Self.ivBytes + Self.tagBytes
        guard raw.count > header, raw[raw.startIndex] == Self.version else { return nil }
        let iv = raw.dropFirst().prefix(Self.ivBytes)
        let tag = raw.dropFirst(1 + Self.ivBytes).prefix(Self.tagBytes)
        guard
            let nonce = try? AES.GCM.Nonce(data: iv),
            let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: raw.dropFirst(header), tag: tag)
        else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: Self.aad(kind))
    }

    /// The payload of `token` read as `type`, or nil if the token doesn't open or holds something
    /// else. Properties the type doesn't name are ignored.
    public func open<Payload: Decodable>(_ kind: TokenKind, _ token: String, as type: Payload.Type)
        -> Payload?
    {
        guard let json = open(kind, token) else { return nil }
        return try? JSONDecoder().decode(type, from: json)
    }

    private static func aad(_ kind: TokenKind) -> Data {
        Data("icloud-mcp/\(kind.rawValue)/v\(version)".utf8)
    }
}

extension TokenSealer: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "[TokenSealer]" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Hashes and random ids that tokens are bound to. Each matches the TypeScript function it is
/// named after, so a token made by one server checks out in the other.
public enum TokenHash {
    /// A short, stable fingerprint of a (long, sealed) client id, for binding codes and tokens to it.
    public static func fingerprint(_ value: String) -> String {
        String(sha256(value).prefix(22))
    }

    /// SHA-256 of the text's UTF-8 bytes, base64url without padding. A PKCE S256 challenge is this
    /// of its verifier.
    public static func sha256(_ value: String) -> String {
        Base64URL.encode(SHA256.hash(data: Data(value.utf8)))
    }

    /// A random identifier for single-use tracking.
    public static func randomID() -> String {
        var generator = SystemRandomNumberGenerator()
        return Base64URL.encode((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
