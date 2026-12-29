import Foundation
import OAuthServer
import ServerSupport

/// The server's settings, read from environment variables once at start.
struct ServerConfig: Sendable {
    /// Decides whether `X-Forwarded-For` sets the client's address.
    enum TrustedProxy: Sendable, Equatable {
        /// A proxy on this machine.
        case loopback
        /// This many proxies in front, such as 1 behind Azure App Service.
        case hops(Int)
    }

    /// Settings of the sign-in server, which is on only when both `PUBLIC_URL` and `OAUTH_TOKEN_KEY`
    /// are set.
    struct SignIn: Sendable {
        var oauth: OAuthConfiguration
        /// The 32-byte key that seals tokens, the only secret the server has. Confirm tokens are sealed
        /// with a key made from it.
        var tokenKey: Data
    }

    /// Settings that make no sense. The message never holds a value, since one of them is a secret.
    struct Invalid: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = "Invalid configuration: \(message)" }
        init(_ invalid: OAuthConfiguration.Invalid) { message = invalid.description }
    }

    /// The commit the image was built from. `swift/Dockerfile` bakes it in, so it names the image that is
    /// running and not the one the app was last told to run.
    var commit: String?
    var host: String
    var port: Int
    var logLevel: ServerLogger.Level
    /// Host names accepted on `/mcp`. Empty accepts any.
    var allowedHosts: [String]
    /// Lower-case Apple IDs that may use the server. Empty allows any.
    var allowedAppleIDs: [String]
    var authFailureLimit: Int
    var authFailureWindow: TimeInterval
    /// A safety net against a runaway agent, not a quota. A write's preview and commit are both calls,
    /// so 30 a minute is about 15 changes.
    var callWindows: [CallKind: [CallWindow]]
    var trustedProxy: TrustedProxy
    var signIn: SignIn?

    init(environment: [String: String]) throws(Invalid) {
        let settings = Settings(environment)
        commit = settings["BUILD_COMMIT"]
        host = settings["HOST"] ?? "0.0.0.0"
        port = try settings.integer("PORT", default: 3000, in: 1...65_535)

        let level = settings["LOG_LEVEL"] ?? "info"
        guard let known = ServerLogger.Level(name: level) else {
            let names = ServerLogger.Level.allCases.map(\.name).joined(separator: ", ")
            throw Invalid("LOG_LEVEL must be one of \(names)")
        }
        logLevel = known

        allowedHosts = settings.list("ALLOWED_HOSTS").map { $0.lowercased() }
        allowedAppleIDs = settings.list("ALLOWED_APPLE_IDS").map { $0.lowercased() }
        authFailureLimit = try settings.integer("AUTH_FAILURE_LIMIT", default: 10)
        authFailureWindow = TimeInterval(try settings.integer("AUTH_FAILURE_WINDOW_SECONDS", default: 900))
        callWindows = [
            .read: [
                .perMinute(try settings.integer("READ_CALLS_PER_MINUTE", default: 120)),
                .perHour(try settings.integer("READ_CALLS_PER_HOUR", default: 1500)),
            ],
            .write: [
                .perMinute(try settings.integer("WRITE_CALLS_PER_MINUTE", default: 30)),
                .perHour(try settings.integer("WRITE_CALLS_PER_HOUR", default: 300)),
            ],
            // Sign-in page attempts per Apple ID, from any address: well above what a person needs.
            .login: [.perMinute(10), .perHour(60)],
        ]
        trustedProxy =
            switch settings["TRUST_PROXY"] {
            case nil, "loopback": .loopback
            default: .hops(try settings.integer("TRUST_PROXY", default: 0, in: 0...10))
            }
        signIn = try Self.signIn(settings, allowedAppleIDs: allowedAppleIDs)
    }

    private static func signIn(
        _ settings: Settings, allowedAppleIDs: [String]
    ) throws(Invalid) -> SignIn? {
        let key = settings["OAUTH_TOKEN_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessLifetime = try settings.integer(
            "OAUTH_ACCESS_TOKEN_TTL_SECONDS", default: 3600, in: 60...86_400)
        let refreshLifetime = try settings.integer(
            "OAUTH_REFRESH_TOKEN_TTL_SECONDS", default: 30 * 86_400, in: 3600...(90 * 86_400))
        if settings["PUBLIC_URL"] == nil, key == nil { return nil }
        guard let publicURL = settings["PUBLIC_URL"], let key else {
            throw Invalid("set both PUBLIC_URL and OAUTH_TOKEN_KEY, or neither")
        }

        let tokenKey = try tokenKey(key)
        do {
            let oauth = try OAuthConfiguration(
                publicURL: publicURL,
                tokenKey: tokenKey,
                extraRedirectURIs: settings.list("OAUTH_REDIRECT_URIS"),
                accessTokenLifetimeSeconds: accessLifetime,
                refreshTokenLifetimeSeconds: refreshLifetime,
                allowedAppleIDs: allowedAppleIDs
            )
            return SignIn(oauth: oauth, tokenKey: tokenKey)
        } catch {
            throw Invalid(error)
        }
    }

    private static func tokenKey(_ text: String) throws(Invalid) -> Data {
        if text.hasPrefix("@Microsoft.KeyVault(") {
            throw Invalid(
                "OAUTH_TOKEN_KEY is an unresolved Key Vault reference. Check the app's identity has Key "
                    + "Vault Secrets User on the vault (infra/oauth-setup.sh)")
        }
        // Node accepts the key without its padding, so this does too.
        let unpadded = text.replacing(/={1,2}$/, with: "")
        let padding = String(repeating: "=", count: (4 - unpadded.count % 4) % 4)
        guard let key = Data(base64Encoded: unpadded + padding), key.count == 32 else {
            throw Invalid(
                "OAUTH_TOKEN_KEY must be 32 random bytes, base64 encoded (openssl rand -base64 32)")
        }
        return key
    }
}

/// Environment variables, with an empty one read as unset so `PORT=` in a file means the default.
private struct Settings {
    let values: [String: String]

    init(_ environment: [String: String]) {
        values = environment.filter { !$0.value.isEmpty }
    }

    subscript(name: String) -> String? { values[name] }

    func list(_ name: String) -> [String] {
        (values[name] ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func integer(
        _ name: String, default fallback: Int, in range: ClosedRange<Int> = 1...Int(Int32.max)
    ) throws(ServerConfig.Invalid) -> Int {
        guard let text = values[name] else { return fallback }
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), range.contains(value)
        else {
            throw ServerConfig.Invalid(
                "\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return value
    }
}
