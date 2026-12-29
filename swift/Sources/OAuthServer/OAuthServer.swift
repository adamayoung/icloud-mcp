public import Foundation
public import ICloudCore
import ServerSupport

/// The server's own OAuth 2.1 authorization server, so Claude.ai, Desktop and mobile (which only
/// speak OAuth to custom connectors) can use it. The user signs in with their Apple ID and an
/// app-specific password on our page; we check them with iCloud and hand the client sealed
/// tokens that carry them.
///
/// It takes plain request values and gives plain response values, so it knows no HTTP framework:
/// `App` asks `handles(path:)`, calls `handle(_:)` and writes what comes back. Statuses, headers
/// and bodies are those of the TypeScript server, which used the MCP SDK's router for the
/// standard endpoints: Claude, ChatGPT and Meta Muse were all tested against those.
public struct OAuthServer: Sendable {
    /// The largest body any endpoint reads (`/register`). `/token` and `/login` stop at 64 kB.
    public static let maxBodyBytes = 102_400
    private static let formBodyBytes = 65_536
    private static let resourceName = "iCloud Mail, Calendar and Contacts"

    /// The issuer: the public origin with a trailing slash, as a browser writes it.
    public let issuer: String
    /// The MCP endpoint URL that tokens are for.
    public let resource: String
    /// URL of the RFC 9728 protected resource metadata, for `WWW-Authenticate` on `/mcp`.
    public let resourceMetadataURL: String

    let grants: Grants
    private let origin: String
    private let allowedAppleIDs: [String]
    private let verifier: any CredentialVerifying
    private let failures: any SignInFailureLimiting
    private let attempts: any SignInAttemptLimiting
    private let logger: any OAuthLogging
    private let now: @Sendable () -> Date
    private let authorizeLimit = RequestLimiter(limit: 100)
    private let tokenLimit = RequestLimiter(limit: 100)
    private let registerLimit = RequestLimiter(limit: 30)

    public init(
        configuration: OAuthConfiguration,
        verifier: any CredentialVerifying,
        failureLimiter: any SignInFailureLimiting,
        attemptLimiter: any SignInAttemptLimiting,
        logger: any OAuthLogging,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        origin = configuration.publicOrigin
        issuer = origin + "/"
        resource = origin + "/mcp"
        resourceMetadataURL = origin + "/.well-known/oauth-protected-resource/mcp"
        guard let resourceURL = WebURL(resource) else {
            throw OAuthConfiguration.Invalid.publicURLNotAnOrigin
        }
        grants = Grants(
            sealer: try TokenSealer(key: configuration.tokenKey),
            resource: resourceURL,
            redirectURIs: configuration.redirectURIs,
            accessLifetime: configuration.accessTokenLifetimeSeconds,
            refreshLifetime: configuration.refreshTokenLifetimeSeconds,
            now: now,
            used: UsedTokens(now: now)
        )
        allowedAppleIDs = configuration.allowedAppleIDs
        self.verifier = verifier
        failures = failureLimiter
        attempts = attemptLimiter
        self.logger = logger
        self.now = now
    }

    // MARK: Bearer tokens, for /mcp

    /// Credentials carried by a valid access token for this resource, or nil.
    public func credentials(forAccessToken token: String) -> AppleCredentials? {
        guard let payload = grants.access(token) else { return nil }
        return try? AppleCredentials(appleID: payload.sub, appPassword: payload.pwd)
    }

    /// Which registered client holds this access token, for the audit log.
    public func client(forAccessToken token: String) -> OAuthClientIdentity? {
        grants.access(token, checkExpiry: false).map { OAuthClientIdentity(id: $0.cid, name: $0.n) }
    }

    // MARK: Routing

    private enum Route {
        case authorizationServerMetadata, protectedResourceMetadata, authorize, token, register, login
    }

    private static func route(_ path: String) -> Route? {
        var path = path.lowercased()
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        switch path {
        case "/.well-known/oauth-authorization-server": return .authorizationServerMetadata
        // Clients that ignore the WWW-Authenticate pointer probe the root path too.
        case "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource":
            return .protectedResourceMetadata
        case "/authorize": return .authorize
        case "/token": return .token
        case "/register": return .register
        case "/login": return .login
        default: return nil
        }
    }

    /// Whether `path` is one of this server's, so `App` need not read a body for any other.
    public func handles(path: String) -> Bool { Self.route(path) != nil }

    /// Answers a request for one of the OAuth paths, or nil when it isn't one (or is a method
    /// `/login` doesn't take), for `App` to answer as it does any unknown path.
    public func handle(_ request: OAuthRequest) async -> OAuthResponse? {
        switch Self.route(request.path) {
        case .authorizationServerMetadata: metadata(request, authorizationServerMetadata)
        case .protectedResourceMetadata: metadata(request, protectedResourceMetadata)
        case .authorize: authorize(request)
        case .token: await token(request)
        case .register: register(request)
        case .login: request.method == "POST" ? await login(request) : nil
        case nil: nil
        }
    }

    // MARK: Metadata

    private var authorizationServerMetadata: JSONText {
        .object([
            (key: "issuer", value: .string(issuer)),
            (key: "authorization_endpoint", value: .string(origin + "/authorize")),
            (key: "response_types_supported", value: .strings(["code"])),
            (key: "code_challenge_methods_supported", value: .strings(["S256"])),
            (key: "token_endpoint", value: .string(origin + "/token")),
            (key: "token_endpoint_auth_methods_supported", value: .strings(["client_secret_post", "none"])),
            (key: "grant_types_supported", value: .strings(["authorization_code", "refresh_token"])),
            (key: "registration_endpoint", value: .string(origin + "/register")),
            // RFC 9207: ChatGPT only uses its stable callback URL for servers that send `iss`.
            (key: "authorization_response_iss_parameter_supported", value: .bool(true)),
        ])
    }

    private var protectedResourceMetadata: JSONText {
        .object([
            (key: "resource", value: .string(resource)),
            (key: "authorization_servers", value: .strings([issuer])),
            (key: "resource_name", value: .string(Self.resourceName)),
        ])
    }

    private func metadata(_ request: OAuthRequest, _ document: JSONText) -> OAuthResponse {
        if request.method == "OPTIONS" { return Self.preflight(request) }
        guard request.method == "GET" else {
            return Self.methodNotAllowed(request, allow: "GET, OPTIONS", cors: true)
        }
        return Self.json(200, document, headers: [Self.anyOrigin])
    }

    // MARK: /register

    private func register(_ request: OAuthRequest) -> OAuthResponse {
        if request.method == "OPTIONS" { return Self.preflight(request) }
        guard request.method == "POST" else {
            return Self.methodNotAllowed(request, allow: "POST", cors: true)
        }

        // Only a JSON body is read; anything else counts as no body at all.
        var body: JSONInput?
        if Self.mediaType(request) == "application/json" {
            guard request.body.count <= Self.maxBodyBytes else { return Self.unreadable(413, cors: true) }
            if !request.body.isEmpty {
                guard let parsed = try? JSONDecoder().decode(JSONInput.self, from: request.body) else {
                    return Self.unreadable(400, cors: true)
                }
                switch parsed {
                case .object, .array: body = parsed
                default: return Self.unreadable(400, cors: true)
                }
            } else {
                body = .object([:])
            }
        }

        var headers = [Self.anyOrigin]
        if let limited = limit(registerLimit, request, what: "client registration", headers: &headers) {
            return limited
        }
        headers.append(Self.noStore)
        do {
            let metadata = try ClientMetadata(body)
            let client = try grants.register(redirectURIs: metadata.redirectURIs, name: metadata.name)
            return Self.json(201, client.json, headers: headers)
        } catch {
            return Self.failure(error, headers: headers)
        }
    }

    // MARK: /authorize

    private func authorize(_ request: OAuthRequest) -> OAuthResponse {
        guard request.method == "GET" || request.method == "POST" else {
            return Self.methodNotAllowed(request, allow: "GET, POST", cors: false)
        }
        if request.method == "POST", Self.isForm(request), request.body.count > Self.maxBodyBytes {
            return Self.unreadable(413, cors: false)
        }
        var headers: [(name: String, value: String)] = []
        if let limited = limit(authorizeLimit, request, what: "authorization", headers: &headers) {
            return limited
        }
        headers.append(Self.noStore)

        let form = request.method == "POST" ? Self.form(request) : FormFields(request.query)

        // First the client and where to send the answer. Until both are known, an error can
        // only be shown, not sent back to the client.
        let client: RegisteredClient
        let redirectURI: String
        do {
            guard let form else { throw Self.noBody }
            var issues = Issues()
            let clientID = issues.text(form, "client_id")
            let asked = issues.optionalText(form, "redirect_uri")
            if let asked, !URLText.isURL(asked) {
                issues.custom("redirect_uri must be a valid URL", at: [.string("redirect_uri")])
            }
            guard issues.isEmpty, let clientID else { throw OAuthFailure.invalidRequest(issues.description) }
            guard let found = grants.client(clientID) else {
                throw OAuthFailure.invalidClient("Invalid client_id")
            }
            client = found
            if let asked {
                guard found.payload.r.contains(where: { Grants.redirectURI(asked, matches: $0) }) else {
                    throw OAuthFailure.invalidRequest("Unregistered redirect_uri")
                }
                redirectURI = asked
            } else if found.payload.r.count == 1, let only = found.payload.r.first {
                redirectURI = only
            } else {
                throw OAuthFailure.invalidRequest(
                    "redirect_uri must be specified when client has multiple registered URIs"
                )
            }
        } catch {
            return Self.failure(error, headers: headers)
        }
        guard let form, let redirect = WebURL(redirectURI) else {
            return Self.failure(OAuthFailure.serverError(), headers: headers)
        }

        // From here on, errors go back to the client as a redirect.
        var state: String?
        do {
            var issues = Issues()
            issues.literal(form, "response_type", "code")
            let challenge = issues.text(form, "code_challenge")
            issues.literal(form, "code_challenge_method", "S256")
            _ = issues.optionalText(form, "scope")
            let askedState = issues.optionalText(form, "state")
            let resource = issues.optionalURL(form, "resource")
            guard issues.isEmpty, let challenge else { throw OAuthFailure.invalidRequest(issues.description) }
            state = askedState

            let sealed = try grants.authorize(
                client: client,
                redirectURI: redirectURI,
                codeChallenge: challenge,
                state: askedState,
                resource: resource
            )
            var page = LoginPage.signIn(
                status: 200,
                .init(request: sealed, redirect: redirect, clientName: client.payload.n)
            )
            page.headers.insert(contentsOf: headers.filter { $0.name != Self.noStore.name }, at: 0)
            return page
        } catch {
            let failure = error as? OAuthFailure ?? .serverError()
            var target = redirect
            target.setQuery(["error": failure.code, "error_description": failure.description])
            if let state, !state.isEmpty { target.setQuery(["state": state]) }
            target.setQuery(["iss": issuer])
            return Self.redirect(302, to: target.href, headers: headers)
        }
    }

    // MARK: /token

    private func token(_ request: OAuthRequest) async -> OAuthResponse {
        if Self.isForm(request), request.body.count > Self.formBodyBytes {
            return Self.unreadable(413, cors: false)
        }
        if request.method == "OPTIONS" { return Self.preflight(request) }
        guard request.method == "POST" else {
            return Self.methodNotAllowed(request, allow: "POST", cors: true)
        }

        var form = Self.form(request)
        // Our clients are public, so there is no secret to check, but some clients put the
        // client_id in a Basic header (client_secret_basic) rather than the form body.
        if form != nil, let clientID = Self.basicClientID(request.header("Authorization")) {
            form?.setIfMissing("client_id", clientID)
        }

        var headers = [Self.anyOrigin]
        if let limited = limit(tokenLimit, request, what: "token", headers: &headers) { return limited }

        let client: RegisteredClient
        do {
            guard let form else { throw Self.noBody }
            var issues = Issues()
            let clientID = issues.text(form, "client_id")
            _ = issues.optionalText(form, "client_secret")
            guard issues.isEmpty, let clientID else { throw OAuthFailure.invalidRequest(issues.description) }
            guard let found = grants.client(clientID) else {
                throw OAuthFailure.invalidClient("Invalid client_id")
            }
            client = found
        } catch {
            return Self.failure(error, headers: headers)
        }

        headers.append(Self.noStore)
        do {
            guard let form else { throw Self.noBody }
            var issues = Issues()
            guard let grantType = issues.text(form, "grant_type") else {
                throw OAuthFailure.invalidRequest(issues.description)
            }
            switch grantType {
            case "authorization_code":
                let code = issues.text(form, "code")
                let verifier = issues.text(form, "code_verifier")
                let redirectURI = issues.optionalText(form, "redirect_uri")
                let resource = issues.optionalURL(form, "resource")
                guard issues.isEmpty, let code, let verifier else {
                    throw OAuthFailure.invalidRequest(issues.description)
                }
                let tokens = try grants.exchangeCode(
                    client,
                    code: code,
                    verifier: verifier,
                    redirectURI: redirectURI,
                    resource: resource
                )
                return Self.json(200, tokens.json, headers: headers)
            case "refresh_token":
                let refreshToken = issues.text(form, "refresh_token")
                _ = issues.optionalText(form, "scope")
                let resource = issues.optionalURL(form, "resource")
                guard issues.isEmpty, let refreshToken else {
                    throw OAuthFailure.invalidRequest(issues.description)
                }
                return Self.json(
                    200, try await refresh(client, refreshToken, resource: resource).json, headers: headers)
            default:
                throw OAuthFailure(
                    code: "unsupported_grant_type",
                    description: "The grant type is not supported by this authorization server."
                )
            }
        } catch {
            return Self.failure(error, headers: headers)
        }
    }

    private func refresh(_ client: RegisteredClient, _ sealed: String, resource: String?) async throws
        -> Grants.Tokens
    {
        let token = try grants.openRefreshToken(client, sealed, resource: resource)

        // Re-check the password, so revoking the app-specific password at Apple ends the sign-in
        // at the next refresh instead of when the refresh token expires.
        let verdict: CredentialVerdict
        do {
            verdict = try await verifier.verify(
                try AppleCredentials(appleID: token.sub, appPassword: token.pwd))
        } catch {
            logger.log(.error, "oauth refresh could not reach iCloud", ["error": Self.label(error)])
            throw OAuthFailure.serverError("Could not reach iCloud to refresh the sign-in. Try again.")
        }
        guard verdict == .ok else {
            logger.log(.warn, "oauth refresh rejected by iCloud", [:])
            throw OAuthFailure.invalidGrant("iCloud no longer accepts this app-specific password")
        }
        guard let tokens = try grants.rotate(client, token) else {
            logger.log(.warn, "oauth refresh token reused", [:])
            throw OAuthFailure.invalidGrant("Refresh token has already been used")
        }
        return tokens
    }

    // MARK: /login

    /// The sign-in form. Checks the Apple ID with iCloud, then redirects with a code.
    private func login(_ request: OAuthRequest) async -> OAuthResponse {
        if Self.isForm(request), request.body.count > Self.formBodyBytes {
            return Self.unreadable(413, cors: false)
        }
        let key = request.clientKey
        func tooMany(_ retryAfter: Duration, scope: String) -> OAuthResponse {
            logger.log(.warn, "oauth login rate limited", ["ip": key, "scope": scope])
            return LoginPage.message(
                status: 429,
                title: "Too many attempts",
                "Wait a few minutes, then try again.",
                headers: [(name: "Retry-After", value: String(Self.wholeSeconds(retryAfter)))]
            )
        }
        if let retryAfter = failures.retryAfter(key) { return tooMany(retryAfter, scope: "ip") }

        let form = Self.form(request) ?? FormFields("")
        guard
            case .text(let sealed) = form["request"], !sealed.isEmpty,
            sealed.utf16.count <= Grants.maxSealedRequestLength,
            let typedAppleID = Self.loginField(form["apple_id"], max: 320),
            let typedPassword = Self.loginField(form["app_password"], max: 128),
            let pending = grants.openRequest(sealed),
            let redirect = WebURL(pending.r)
        else {
            return LoginPage.message(
                status: 400,
                title: "Sign-in link expired",
                "Go back to the app you were connecting and start again."
            )
        }

        let appleID = typedAppleID.trimmingCharacters(in: Self.whitespace)
        let password = String(typedPassword.unicodeScalars.filter { !Self.whitespace.contains($0) })
        func retry(_ status: Int, _ error: String) -> OAuthResponse {
            LoginPage.signIn(
                status: status,
                .init(
                    request: sealed, redirect: redirect, clientName: pending.n, appleID: appleID, error: error
                )
            )
        }

        guard let credentials = try? AppleCredentials(appleID: appleID, appPassword: password) else {
            return retry(400, "Enter your Apple ID and an app-specific password.")
        }
        if !allowedAppleIDs.isEmpty, !allowedAppleIDs.contains(appleID.lowercased()) {
            failures.recordFailure(key)
            logger.log(.warn, "oauth login rejected", ["ip": key, "reason": "apple_id_not_allowed"])
            return retry(403, "This Apple ID isn't allowed on this server.")
        }

        // Counts as a possible failure until iCloud answers.
        let release: @Sendable () -> Void
        switch failures.begin(key, credentials) {
        case .refused(let retryAfter): return tooMany(retryAfter, scope: "ip")
        case .allowed(let done): release = done
        }
        defer { release() }

        if let retryAfter = attempts.take(appleID: appleID) { return tooMany(retryAfter, scope: "account") }
        let verdict: CredentialVerdict
        do {
            verdict = try await verifier.verify(credentials)
        } catch {
            logger.log(.error, "oauth login could not reach iCloud", ["error": Self.label(error)])
            return retry(502, "Couldn't reach iCloud to check your password. Try again in a moment.")
        }
        guard verdict == .ok else {
            failures.recordFailure(key)
            logger.log(.warn, "oauth login rejected", ["ip": key, "reason": "icloud_rejected"])
            return retry(401, "iCloud didn't accept that Apple ID and app-specific password.")
        }

        guard let location = try? grants.issueCode(pending, credentials, issuer: issuer) else {
            return Self.failure(OAuthFailure.serverError(), headers: [])
        }
        logger.log(.info, "oauth login", ["ip": key])
        return Self.redirect(
            303,
            to: location,
            headers: [Self.noStore, (name: "Referrer-Policy", value: "no-referrer")]
        )
    }

    /// What JavaScript's `\s` and `trim` count as white space.
    private static let whitespace = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "\u{FEFF}"))

    /// A form field that may be missing (then empty) but not repeated or over-long.
    private static func loginField(_ field: FormFields.Field, max: Int) -> String? {
        switch field {
        case .missing: ""
        case .text(let value): value.utf16.count <= max ? value : nil
        case .list: nil
        }
    }

    // MARK: Limits

    /// Counts the request against `limiter` and adds the `RateLimit` headers every answer
    /// carries. Returns the 429 when the caller is over the limit.
    private func limit(
        _ limiter: RequestLimiter,
        _ request: OAuthRequest,
        what: String,
        headers: inout [(name: String, value: String)]
    ) -> OAuthResponse? {
        let verdict = limiter.hit(request.clientKey, now: now())
        headers += [
            (name: "RateLimit-Policy", value: "\(limiter.limit);w=\(limiter.windowSeconds)"),
            (name: "RateLimit-Limit", value: String(limiter.limit)),
            (name: "RateLimit-Remaining", value: String(verdict.remaining)),
            (name: "RateLimit-Reset", value: String(verdict.resetSeconds)),
        ]
        guard !verdict.allowed else { return nil }
        return Self.json(
            429,
            OAuthFailure.tooManyRequests(what).json,
            headers: headers + [(name: "Retry-After", value: String(verdict.resetSeconds))]
        )
    }

    private static func wholeSeconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) + (duration.components.attoseconds > 0 ? 1 : 0)
    }

    // MARK: Requests

    private static let noBody = OAuthFailure.invalidRequest(
        {
            var issues = Issues()
            issues.wrongType(expected: "object", received: "undefined")
            return issues.description
        }()
    )

    private static func mediaType(_ request: OAuthRequest) -> String? {
        request.header("Content-Type")?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func isForm(_ request: OAuthRequest) -> Bool {
        mediaType(request) == "application/x-www-form-urlencoded"
    }

    /// The form body, or nil when the request isn't a form: then it has no fields at all.
    private static func form(_ request: OAuthRequest) -> FormFields? {
        isForm(request) ? FormFields(String(decoding: request.body, as: UTF8.self)) : nil
    }

    /// The client id of `Authorization: Basic base64(client_id:secret)`, percent-decoded.
    private static func basicClientID(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2, parts[0].lowercased() == "basic",
            header.first != " ", header.first != "\t",
            let decoded = Data(base64Encoded: padded(String(parts[1]))),
            let colon = decoded.firstIndex(of: UInt8(ascii: ":"))
        else { return nil }
        let raw = String(decoding: decoded[..<colon], as: UTF8.self)
        guard let clientID = raw.removingPercentEncoding, !clientID.isEmpty else { return nil }
        return clientID
    }

    private static func padded(_ base64: String) -> String {
        let bare = base64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return bare + String(repeating: "=", count: (4 - bare.count % 4) % 4)
    }

    // MARK: Responses

    private static let anyOrigin = (name: "Access-Control-Allow-Origin", value: "*")
    private static let noStore = (name: "Cache-Control", value: "no-store")

    private static func json(_ status: Int, _ value: JSONText, headers: [(name: String, value: String)])
        -> OAuthResponse
    {
        OAuthResponse(
            status: status,
            headers: headers + [(name: "Content-Type", value: "application/json; charset=utf-8")],
            body: Data(value.compact.utf8)
        )
    }

    private static func failure(_ error: any Error, headers: [(name: String, value: String)]) -> OAuthResponse
    {
        let failure = error as? OAuthFailure ?? .serverError()
        return json(failure.status, failure.json, headers: headers)
    }

    private static func methodNotAllowed(_ request: OAuthRequest, allow: String, cors: Bool) -> OAuthResponse
    {
        json(
            405,
            OAuthFailure.methodNotAllowed(request.method).json,
            headers: (cors ? [anyOrigin] : []) + [(name: "Allow", value: allow)]
        )
    }

    /// A CORS preflight, answered as the `cors` package answers it.
    private static func preflight(_ request: OAuthRequest) -> OAuthResponse {
        var headers = [
            anyOrigin,
            (name: "Access-Control-Allow-Methods", value: "GET,HEAD,PUT,PATCH,POST,DELETE"),
            (name: "Vary", value: "Access-Control-Request-Headers"),
        ]
        if let asked = request.header("Access-Control-Request-Headers") {
            headers.append((name: "Access-Control-Allow-Headers", value: asked))
        }
        headers.append((name: "Content-Length", value: "0"))
        return OAuthResponse(status: 204, headers: headers)
    }

    /// A body that is too large or isn't JSON. The TypeScript server answers these from its
    /// catch-all error handler, in the shape it uses for `/mcp`.
    private static func unreadable(_ status: Int, cors: Bool) -> OAuthResponse {
        let message = status == 413 ? "Request too large" : "Parse error"
        let error: JSONText = .object([
            (key: "code", value: .number(-32700)), (key: "message", value: .string(message)),
        ])
        return json(
            status,
            .object([
                (key: "jsonrpc", value: .string("2.0")), (key: "error", value: error),
                (key: "id", value: .null),
            ]),
            headers: cors ? [anyOrigin] : []
        )
    }

    private static func redirect(_ status: Int, to location: String, headers: [(name: String, value: String)])
        -> OAuthResponse
    {
        let phrase = status == 303 ? "See Other" : "Found"
        return OAuthResponse(
            status: status,
            headers: headers + [
                (name: "Location", value: location),
                (name: "Vary", value: "Accept"),
                (name: "Content-Type", value: "text/plain; charset=utf-8"),
            ],
            body: Data("\(phrase). Redirecting to \(location)".utf8)
        )
    }

    /// What may be logged about an error: an iCloud error's own text, which is safe to show, or
    /// only the type of anything else, whose text could quote an address.
    private static func label(_ error: any Error) -> String {
        if let known = error as? ICloudError { return "\(known)" }
        return String(describing: type(of: error))
    }
}

/// What a registration request may hold, checked field by field as the MCP SDK's schema does.
struct ClientMetadata {
    var redirectURIs: [String] = []
    var name: String?

    private static let texts = [
        "token_endpoint_auth_method", "application_type", "client_name", "scope", "policy_uri", "software_id",
        "software_version", "software_statement",
    ]
    private static let lists = ["grant_types", "response_types", "contacts"]
    private static let urls = ["client_uri", "logo_uri", "tos_uri", "jwks_uri"]
    /// Schema order, which is the order problems are reported in.
    private static let order = [
        "redirect_uris", "token_endpoint_auth_method", "grant_types", "response_types", "application_type",
        "client_name", "client_uri", "logo_uri", "scope", "contacts", "tos_uri", "policy_uri", "jwks_uri",
        "software_id", "software_version", "software_statement",
    ]

    init(_ body: JSONInput?) throws {
        var issues = Issues()
        guard case .object(let fields) = body else {
            issues.wrongType(expected: "object", received: body?.typeName ?? "undefined")
            throw OAuthFailure.invalidClientMetadata(issues.description)
        }
        for name in Self.order {
            let value = fields[name]
            if name == "redirect_uris" {
                guard case .array(let items) = value else {
                    issues.wrongType(
                        expected: "array", received: value?.typeName ?? "undefined", at: [.string(name)])
                    continue
                }
                for (index, item) in items.enumerated() {
                    if let uri = Self.url(item, &issues, at: [.string(name), .number(index)]) {
                        redirectURIs.append(uri)
                    }
                }
            } else if let value {
                if Self.texts.contains(name) {
                    guard case .string(let text) = value else {
                        issues.wrongType(expected: "string", received: value.typeName, at: [.string(name)])
                        continue
                    }
                    if name == "client_name" { self.name = text }
                } else if Self.lists.contains(name) {
                    guard case .array(let items) = value else {
                        issues.wrongType(expected: "array", received: value.typeName, at: [.string(name)])
                        continue
                    }
                    for (index, item) in items.enumerated() {
                        if case .string = item { continue }
                        issues.wrongType(
                            expected: "string", received: item.typeName, at: [.string(name), .number(index)])
                    }
                } else if Self.urls.contains(name) {
                    // An empty logo or terms link means none.
                    if case .string("") = value, name == "logo_uri" || name == "tos_uri" { continue }
                    _ = Self.url(value, &issues, at: [.string(name)])
                }
            }
        }
        guard issues.isEmpty else { throw OAuthFailure.invalidClientMetadata(issues.description) }
    }

    private static func url(_ value: JSONInput, _ issues: inout Issues, at path: [JSONText] = []) -> String? {
        guard case .string(let text) = value else {
            issues.wrongType(expected: "string", received: value.typeName, at: path)
            return nil
        }
        guard URLText.isURL(text) else {
            issues.notURL(at: path, thenUnparseable: true)
            return nil
        }
        guard !URLText.isUnsafe(text) else {
            issues.custom("URL cannot use javascript:, data:, or vbscript: scheme", at: path)
            return nil
        }
        return text
    }
}
