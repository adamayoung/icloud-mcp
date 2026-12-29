import Foundation
import ICloudCore
import ServerSupport

// Payloads inside sealed tokens. Short keys keep the tokens small, and they are the TypeScript
// server's keys: a token sealed by either server has to open in the other.

struct ClientPayload: Codable {
    /// Redirect URIs.
    var r: [String]
    /// Client name.
    var n: String?
    /// Issued at, in seconds.
    var iat: Int
}

/// A pending authorization: what the sign-in form posts back.
struct RequestPayload: Codable {
    /// Fingerprint of the client id.
    var cid: String
    /// Redirect URI.
    var r: String
    /// PKCE code challenge.
    var cc: String
    /// The client's `state`.
    var st: String?
    var n: String?
    var exp: Int
}

struct CodePayload: Codable {
    var cid: String
    var r: String
    var cc: String
    var jti: String
    var exp: Int
    var sub: String
    var pwd: String
}

/// `n`: the client's registered name, carried for the audit log (older tokens lack it).
struct AccessPayload: Codable {
    var cid: String
    var n: String?
    var exp: Int
    var sub: String
    var pwd: String
}

struct RefreshPayload: Codable {
    var cid: String
    var n: String?
    var jti: String
    var exp: Int
    var sub: String
    var pwd: String
}

/// A registered client, as its sealed id describes it.
struct RegisteredClient {
    var id: String
    var payload: ClientPayload

    var fingerprint: String { TokenHash.fingerprint(id) }

    var json: JSONText {
        .object(dropping: [
            "client_id": .string(id),
            "client_id_issued_at": .number(payload.iat),
            "client_name": payload.n.map { .string($0) },
            "redirect_uris": .strings(payload.r),
            "token_endpoint_auth_method": .string("none"),
            "grant_types": .strings(["authorization_code", "refresh_token"]),
            "response_types": .strings(["code"]),
        ])
    }
}

/// The stateless part of the authorization server: what a client id, code or token holds, and
/// which exchanges are allowed.
///
/// Nothing is stored: a registered client's id is its own sealed metadata, and authorization
/// codes, access tokens and refresh tokens are sealed envelopes holding the Apple ID and
/// app-specific password plus an expiry. The server's token key is the only secret it keeps.
struct Grants: Sendable {
    static let codeLifetimeSeconds = 60
    static let requestLifetimeSeconds = 15 * 60
    static let maxRedirectURIs = 5
    /// Longest OAuth `state` accepted, in bytes. Longer is refused: it must come back unchanged.
    static let maxStateBytes = 4096
    /// Room for a sealed request with the longest state, even if JSON has to escape all of it.
    static let maxSealedRequestLength = 40_000

    let sealer: TokenSealer
    /// The MCP endpoint URL. Tokens are only for this resource.
    let resource: WebURL
    let redirectURIs: [String]
    let accessLifetime: Int
    let refreshLifetime: Int
    let now: @Sendable () -> Date
    let used: UsedTokens

    var seconds: Int { Int(now().timeIntervalSince1970.rounded(.down)) }

    private func expiry(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

    // MARK: Clients

    /// Claude's hosted callback (and any configured extras) exactly, or any loopback port and path.
    func isAllowedRedirectURI(_ uri: String) -> Bool {
        if redirectURIs.contains(uri) { return true }
        guard uri.utf16.count <= 512, let url = WebURL(uri) else { return false }
        return url.scheme == "http" && url.isLoopback && (url.fragment ?? "").isEmpty
    }

    func register(redirectURIs uris: [String], name: String?) throws -> RegisteredClient {
        guard !uris.isEmpty, uris.count <= Self.maxRedirectURIs else {
            throw OAuthFailure.invalidClientMetadata("Register 1 to \(Self.maxRedirectURIs) redirect_uris")
        }
        for uri in uris where !isAllowedRedirectURI(uri) {
            throw OAuthFailure.invalidClientMetadata("redirect_uri not allowed: \(uri.utf16Prefix(200))")
        }
        // Every client is public: PKCE protects the code, and a secret derived from a stateless
        // id would protect nothing.
        let payload = ClientPayload(r: uris, n: name?.utf16Prefix(100), iat: seconds)
        return RegisteredClient(id: try sealer.seal(.client, payload), payload: payload)
    }

    func client(_ id: String) -> RegisteredClient? {
        guard let payload = sealer.open(.client, id, as: ClientPayload.self), !payload.r.isEmpty else {
            return nil
        }
        // A client registered with a redirect URI that's since been removed from config can't be used.
        guard payload.r.allSatisfy(isAllowedRedirectURI) else { return nil }
        return RegisteredClient(id: id, payload: payload)
    }

    /// Whether a requested redirect URI is one the client registered. Loopback URIs may differ in
    /// port (RFC 8252 section 7.3: native apps get theirs from the OS); anything else is exact.
    static func redirectURI(_ requested: String, matches registered: String) -> Bool {
        if requested == registered { return true }
        guard let asked = WebURL(requested), let known = WebURL(registered), asked.isLoopback,
            known.isLoopback
        else { return false }
        return asked.scheme == known.scheme && asked.hostname == known.hostname
            && asked.pathname == known.pathname && (asked.query ?? "") == (known.query ?? "")
    }

    // MARK: Authorization

    /// Checks an authorization request and seals it for the sign-in form.
    func authorize(
        client: RegisteredClient,
        redirectURI: String,
        codeChallenge: String,
        state: String?,
        resource: String?
    ) throws -> String {
        try checkResource(resource)
        guard (43...128).contains(codeChallenge.utf16.count) else {
            throw OAuthFailure.invalidRequest("code_challenge must be an S256 challenge")
        }
        if let state, state.utf8.count > Self.maxStateBytes {
            throw OAuthFailure.invalidRequest("state must be at most \(Self.maxStateBytes) bytes")
        }
        let request = RequestPayload(
            cid: client.fingerprint,
            r: redirectURI,
            cc: codeChallenge,
            st: state,
            n: client.payload.n,
            exp: seconds + Self.requestLifetimeSeconds
        )
        return try sealer.seal(.request, request)
    }

    /// The pending authorization behind a sign-in form, or nil if forged or expired.
    func openRequest(_ sealed: String) -> RequestPayload? {
        guard let request = sealer.open(.request, sealed, as: RequestPayload.self), request.exp > seconds
        else { return nil }
        return request
    }

    /// After a successful sign-in: the redirect URL carrying a fresh authorization code.
    func issueCode(_ request: RequestPayload, _ credentials: AppleCredentials, issuer: String) throws
        -> String
    {
        let code = try sealer.seal(
            .code,
            CodePayload(
                cid: request.cid,
                r: request.r,
                cc: request.cc,
                jti: TokenHash.randomID(),
                exp: seconds + Self.codeLifetimeSeconds,
                sub: credentials.appleID,
                pwd: credentials.appPassword
            )
        )
        guard var url = WebURL(request.r) else { throw OAuthFailure.serverError() }
        url.setQuery(["code": code])
        if let state = request.st { url.setQuery(["state": state]) }
        url.setQuery(["iss": issuer])
        return url.href
    }

    // MARK: Tokens

    struct Tokens {
        var accessToken: String
        var expiresIn: Int
        var refreshToken: String

        var json: JSONText {
            .object([
                (key: "access_token", value: .string(accessToken)),
                (key: "token_type", value: .string("Bearer")),
                (key: "expires_in", value: .number(expiresIn)),
                (key: "refresh_token", value: .string(refreshToken)),
            ])
        }
    }

    func openCode(_ client: RegisteredClient, _ sealed: String) throws -> CodePayload {
        guard let code = sealer.open(.code, sealed, as: CodePayload.self), !code.sub.isEmpty,
            !code.pwd.isEmpty
        else { throw OAuthFailure.invalidGrant("Invalid authorization code") }
        guard code.exp > seconds else { throw OAuthFailure.invalidGrant("Authorization code has expired") }
        guard code.cid == client.fingerprint else {
            throw OAuthFailure.invalidGrant("Authorization code was issued to another client")
        }
        return code
    }

    func exchangeCode(
        _ client: RegisteredClient,
        code sealed: String,
        verifier: String,
        redirectURI: String?,
        resource: String?
    ) throws -> Tokens {
        guard TokenHash.sha256(verifier) == (try openCode(client, sealed)).cc else {
            throw OAuthFailure.invalidGrant("code_verifier does not match the challenge")
        }
        let code = try openCode(client, sealed)
        if let redirectURI, redirectURI != code.r {
            throw OAuthFailure.invalidGrant("redirect_uri does not match the authorization request")
        }
        try checkResource(resource)
        guard used.consume(code.jti, expiresAt: expiry(code.exp)) else {
            throw OAuthFailure.invalidGrant("Authorization code has already been used")
        }
        return try issueTokens(
            cid: code.cid,
            name: client.payload.n,
            sub: code.sub,
            pwd: code.pwd,
            refreshExpiry: seconds + refreshLifetime
        )
    }

    /// The first half of a refresh: the token is this client's and still valid. The caller then
    /// checks the password with iCloud before `rotate` spends the token.
    func openRefreshToken(_ client: RegisteredClient, _ sealed: String, resource: String?) throws
        -> RefreshPayload
    {
        guard let token = sealer.open(.refresh, sealed, as: RefreshPayload.self), !token.sub.isEmpty,
            !token.pwd.isEmpty
        else { throw OAuthFailure.invalidGrant("Invalid refresh token") }
        guard token.exp > seconds else { throw OAuthFailure.invalidGrant("Refresh token has expired") }
        guard token.cid == client.fingerprint else {
            throw OAuthFailure.invalidGrant("Refresh token was issued to another client")
        }
        try checkResource(resource)
        return token
    }

    /// Rotate: the old refresh token is spent; the new one keeps the original sign-in's expiry.
    /// Nil when the token was already used.
    func rotate(_ client: RegisteredClient, _ token: RefreshPayload) throws -> Tokens? {
        guard used.consume(token.jti, expiresAt: expiry(token.exp)) else { return nil }
        return try issueTokens(
            cid: token.cid,
            name: client.payload.n,
            sub: token.sub,
            pwd: token.pwd,
            refreshExpiry: token.exp
        )
    }

    private func issueTokens(cid: String, name: String?, sub: String, pwd: String, refreshExpiry: Int) throws
        -> Tokens
    {
        let now = seconds
        let accessExpiry = min(now + accessLifetime, refreshExpiry)
        let name = name?.utf16Prefix(100)
        return Tokens(
            accessToken: try sealer.seal(
                .access, AccessPayload(cid: cid, n: name, exp: accessExpiry, sub: sub, pwd: pwd)),
            expiresIn: accessExpiry - now,
            refreshToken: try sealer.seal(
                .refresh,
                RefreshPayload(
                    cid: cid, n: name, jti: TokenHash.randomID(), exp: refreshExpiry, sub: sub, pwd: pwd)
            )
        )
    }

    /// What a valid access token holds, or nil. `checkExpiry` is off only for the audit label.
    func access(_ token: String, checkExpiry: Bool = true) -> AccessPayload? {
        guard let payload = sealer.open(.access, token, as: AccessPayload.self), !payload.sub.isEmpty,
            !payload.pwd.isEmpty
        else { return nil }
        return !checkExpiry || payload.exp > seconds ? payload : nil
    }

    /// RFC 8707 resource indicator. We protect one resource, so accept its URL or the bare origin
    /// (some clients send that), with or without a trailing slash.
    func checkResource(_ text: String?) throws {
        guard let text else { return }
        let asked = WebURL(text)
        var path = asked?.pathname ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        guard let asked, asked.origin == resource.origin, (asked.query ?? "").isEmpty,
            (asked.fragment ?? "").isEmpty,
            path.isEmpty || path == resource.pathname
        else { throw OAuthFailure.invalidTarget("This server only issues tokens for \(resource.href)") }
    }
}
