public import Foundation
public import ICloudCore

/// One HTTP request, as plain values. `App` builds it from whatever the HTTP framework hands it.
public struct OAuthRequest: Sendable {
    /// Upper case, such as `GET`.
    public var method: String
    /// The path without the query string.
    public var path: String
    /// The query string without its `?`, still encoded. Empty when there is none.
    public var query: String
    public var headers: [(name: String, value: String)]
    /// The whole body. Pass at most `OAuthServer.maxBodyBytes + 1` bytes: more is refused anyway.
    public var body: Data
    /// What limits are counted against: the caller's IP address as the trusted proxy reports it,
    /// without a port. The same key the failed-sign-in limiter uses on `/mcp`.
    public var clientKey: String

    public init(
        method: String,
        path: String,
        query: String = "",
        headers: [(name: String, value: String)] = [],
        body: Data = Data(),
        clientKey: String
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.clientKey = clientKey
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// One HTTP response, as plain values.
public struct OAuthResponse: Sendable {
    public var status: Int
    public var headers: [(name: String, value: String)]
    public var body: Data

    public init(status: Int, headers: [(name: String, value: String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The body as text.
    public var text: String { String(decoding: body, as: UTF8.self) }
}

/// What iCloud said about an Apple ID and app-specific password.
public enum CredentialVerdict: Sendable, Equatable {
    case ok, rejected
}

/// Checks an Apple ID and app-specific password with iCloud. Throws when iCloud can't be reached,
/// so the caller can tell "wrong password" from "try again". `App` passes the IMAP login check;
/// this target never sees mail.
public protocol CredentialVerifying: Sendable {
    func verify(_ credentials: AppleCredentials) async throws -> CredentialVerdict
}

/// Whether credentials may be tried now. When they may, call `release` once iCloud has answered.
public enum SignInAttempt: Sendable {
    case allowed(release: @Sendable () -> Void)
    case refused(retryAfter: Duration)
}

/// The per-IP counter of failed authentication attempts, shared with `/mcp`: the only brute-force
/// protection the server has. `App` adapts `FailedAuthLimiter` to it.
public protocol SignInFailureLimiting: Sendable {
    /// How long until `key` may try again, or nil if it isn't blocked.
    func retryAfter(_ key: String) -> Duration?
    func recordFailure(_ key: String)
    /// Starts trying `credentials` for `key`, unless its failures plus the other credentials
    /// still being checked already fill the limit.
    func begin(_ key: String, _ credentials: AppleCredentials) -> SignInAttempt
}

/// Caps sign-in attempts per Apple ID, whatever IP they come from. `App` adapts the tool call
/// limiter's `login` kind to it.
public protocol SignInAttemptLimiting: Sendable {
    /// Counts one attempt. Nil when it may go ahead, otherwise how long to wait.
    func take(appleID: String) -> Duration?
}

public enum OAuthLogLevel: String, Sendable {
    case info, warn, error
}

/// Where sign-in events are logged. Fields are short labels (an IP, a reason): never the Apple
/// ID, a password, a code or a token.
public protocol OAuthLogging: Sendable {
    func log(_ level: OAuthLogLevel, _ message: String, _ fields: [String: String])
}

/// OAuth settings, from `PUBLIC_URL`, `OAUTH_TOKEN_KEY` and the other `OAUTH_*` variables.
public struct OAuthConfiguration: Sendable {
    /// Where Claude's hosted apps (claude.ai, Desktop, mobile, Cowork) send the OAuth response.
    public static let claudeRedirectURI = "https://claude.ai/api/mcp/auth_callback"

    public enum Invalid: Error, Sendable, Equatable, CustomStringConvertible {
        case publicURLNotHTTPS
        case publicURLNotAnOrigin
        case tokenKeyNot32Bytes
        case redirectURINotHTTPS

        /// The message the TypeScript server stops with. It never holds a configured value.
        public var description: String {
            switch self {
            case .publicURLNotHTTPS: "Invalid configuration: PUBLIC_URL must be https (except on localhost)"
            case .publicURLNotAnOrigin:
                "Invalid configuration: PUBLIC_URL must be an origin, e.g. https://host"
            case .tokenKeyNot32Bytes:
                "Invalid configuration: OAUTH_TOKEN_KEY must be 32 random bytes, base64 encoded "
                    + "(openssl rand -base64 32)"
            case .redirectURINotHTTPS: "Invalid configuration: OAUTH_REDIRECT_URIS must be https URLs"
            }
        }
    }

    /// Public origin of this server, such as `https://mcp.example.com`. Also the OAuth issuer.
    public let publicOrigin: String
    /// 32-byte AES-256-GCM key that seals OAuth tokens. The only server-side secret.
    let tokenKey: Data
    public let accessTokenLifetimeSeconds: Int
    /// Absolute lifetime of a sign-in: rotated refresh tokens keep the first one's expiry.
    public let refreshTokenLifetimeSeconds: Int
    /// Exact non-loopback redirect URIs clients may register: Claude's, then the extra ones.
    /// Loopback (Claude Code) is always allowed.
    public let redirectURIs: [String]
    /// Lower-cased Apple IDs allowed to sign in. Empty allows any.
    public let allowedAppleIDs: [String]

    public init(
        publicURL: String,
        tokenKey: Data,
        extraRedirectURIs: [String] = [],
        accessTokenLifetimeSeconds: Int = 3600,
        refreshTokenLifetimeSeconds: Int = 30 * 86_400,
        allowedAppleIDs: [String] = []
    ) throws(Invalid) {
        guard let url = WebURL(publicURL) else { throw .publicURLNotAnOrigin }
        guard url.scheme == "https" || WebURL.loopbackHosts.contains(url.hostname) else {
            throw .publicURLNotHTTPS
        }
        guard url.pathname == "/", (url.query ?? "").isEmpty, (url.fragment ?? "").isEmpty else {
            throw .publicURLNotAnOrigin
        }
        guard tokenKey.count == 32 else { throw .tokenKeyNot32Bytes }
        for uri in extraRedirectURIs {
            guard WebURL(uri)?.scheme == "https" else { throw .redirectURINotHTTPS }
        }
        publicOrigin = url.origin
        self.tokenKey = tokenKey
        self.accessTokenLifetimeSeconds = accessTokenLifetimeSeconds
        self.refreshTokenLifetimeSeconds = refreshTokenLifetimeSeconds
        redirectURIs = [Self.claudeRedirectURI] + extraRedirectURIs
        self.allowedAppleIDs = allowedAppleIDs.map { $0.lowercased() }
    }
}

extension OAuthConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "OAuthConfiguration(\(publicOrigin))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The OAuth client an access token was issued to, for the audit log: the short fingerprint of
/// its (long, sealed) client id, and the name it registered with.
public struct OAuthClientIdentity: Sendable, Equatable {
    public var id: String
    public var name: String?

    public init(id: String, name: String? = nil) {
        self.id = id
        self.name = name
    }
}
