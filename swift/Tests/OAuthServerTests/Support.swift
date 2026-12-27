import Foundation
import ICloudCore
import OAuthServer
import ServerSupport
import Synchronization

/// A clock the test moves by hand.
final class TestClock: Sendable {
    private let value: Mutex<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_796_299_200)) {  // 2026-12-03T12:00:00Z
        value = Mutex(start)
    }

    var now: Date { value.withLock { $0 } }

    func advance(_ seconds: TimeInterval) { value.withLock { $0.addTimeInterval(seconds) } }
}

/// Stands in for iCloud: one Apple ID and password are right, unless told otherwise.
final class FakeICloud: CredentialVerifying {
    enum Answer: String, Sendable { case ok, rejected, unreachable }
    struct Unreachable: Error {}

    static let appleID = "me@icloud.com"
    static let password = "abcd-efgh-ijkl-mnop"

    private struct State {
        var answer = Answer.ok
        var calls = 0
        var gate: [CheckedContinuation<Void, Never>]?
    }
    private let state = Mutex(State())

    var answer: Answer {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }

    var calls: Int { state.withLock { $0.calls } }

    /// From now on, checks wait until `open()`.
    func close() { state.withLock { $0.gate = [] } }

    func open() {
        let waiting = state.withLock { state in
            defer { state.gate = nil }
            return state.gate ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    func verify(_ credentials: AppleCredentials) async throws -> CredentialVerdict {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = state.withLock { state in
                state.calls += 1
                guard state.gate != nil else { return false }
                state.gate?.append(continuation)
                return true
            }
            if !held { continuation.resume() }
        }
        let answer = answer
        if answer == .unreachable { throw Unreachable() }
        let right = credentials.appleID == Self.appleID && credentials.appPassword == Self.password
        return right && answer == .ok ? .ok : .rejected
    }
}

/// The TypeScript `FailedAuthLimiter`, as far as sign-in uses it: failures per client key in a
/// fixed window, with credentials still being checked counted as possible failures.
final class FakeFailureLimiter: SignInFailureLimiting {
    private struct State {
        var failures: [String: (count: Int, resetAt: Date)] = [:]
        var pending: [String: [String: Int]] = [:]
    }

    private let state = Mutex(State())
    private let limit: Int
    private let window: TimeInterval
    private let clock: TestClock

    init(limit: Int = 3, window: TimeInterval = 900, clock: TestClock) {
        self.limit = limit
        self.window = window
        self.clock = clock
    }

    private func current(_ state: inout State, _ key: String) -> (count: Int, resetAt: Date)? {
        guard let entry = state.failures[key], entry.resetAt > clock.now else {
            state.failures[key] = nil
            return nil
        }
        return entry
    }

    private func retryAfter(_ state: inout State, _ key: String) -> Duration? {
        guard let entry = current(&state, key), entry.count >= limit else { return nil }
        return .milliseconds(Int64(entry.resetAt.timeIntervalSince(clock.now) * 1000))
    }

    func retryAfter(_ key: String) -> Duration? {
        state.withLock { retryAfter(&$0, key) }
    }

    func recordFailure(_ key: String) {
        state.withLock { state in
            let entry = current(&state, key) ?? (count: 0, resetAt: clock.now.addingTimeInterval(window))
            state.failures[key] = (count: entry.count + 1, resetAt: entry.resetAt)
        }
    }

    func begin(_ key: String, _ credentials: AppleCredentials) -> SignInAttempt {
        let hash = "\(credentials.appleID)\u{0}\(credentials.appPassword)"
        return state.withLock { state in
            if let retryAfter = retryAfter(&state, key) { return .refused(retryAfter: retryAfter) }
            let pending = state.pending[key] ?? [:]
            if !pending.isEmpty, pending[hash] == nil,
                (current(&state, key)?.count ?? 0) + pending.count >= limit
            {
                return .refused(retryAfter: .seconds(1))
            }
            state.pending[key, default: [:]][hash, default: 0] += 1
            let released = Mutex(false)
            return .allowed(release: { [self] in
                guard
                    released.withLock({ done in
                        defer { done = true }
                        return !done
                    })
                else { return }
                self.state.withLock { state in
                    let uses = (state.pending[key]?[hash] ?? 1) - 1
                    state.pending[key]?[hash] = uses > 0 ? uses : nil
                    if state.pending[key]?.isEmpty == true { state.pending[key] = nil }
                }
            })
        }
    }
}

/// The TypeScript `ToolCallLimiter`'s `login` kind: ten attempts a minute and sixty an hour per
/// Apple ID, however it is typed.
final class FakeAttemptLimiter: SignInAttemptLimiting {
    private let counters = Mutex<[String: (count: Int, resetAt: Date)]>([:])
    private let windows: [(limit: Int, seconds: TimeInterval)] = [(10, 60), (60, 3600)]
    private let clock: TestClock

    init(clock: TestClock) { self.clock = clock }

    func take(appleID: String) -> Duration? {
        let account = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let now = clock.now
        return counters.withLock { counters in
            var wait: TimeInterval?
            for window in windows {
                let key = "\(account):\(window.seconds)"
                if let counter = counters[key], counter.resetAt > now, counter.count >= window.limit {
                    wait = max(wait ?? 0, counter.resetAt.timeIntervalSince(now))
                }
            }
            if let wait { return .milliseconds(Int64(wait * 1000)) }
            for window in windows {
                let key = "\(account):\(window.seconds)"
                if let counter = counters[key], counter.resetAt > now {
                    counters[key] = (counter.count + 1, counter.resetAt)
                } else {
                    counters[key] = (1, now.addingTimeInterval(window.seconds))
                }
            }
            return nil
        }
    }
}

/// Keeps what was logged, to check it against the TypeScript server's lines and for secrets.
final class LogRecorder: OAuthLogging {
    struct Line: Equatable, Sendable {
        var level: String
        var message: String
        var fields: [String: String]
    }

    private let lines = Mutex<[Line]>([])

    func log(_ level: OAuthLogLevel, _ message: String, _ fields: [String: String]) {
        lines.withLock { $0.append(Line(level: level.rawValue, message: message, fields: fields)) }
    }

    var all: [Line] { lines.withLock { $0 } }

    func take() -> [Line] {
        lines.withLock { lines in
            defer { lines = [] }
            return lines
        }
    }

    /// Everything logged, as one text to search for secrets.
    var text: String {
        all.map { "\($0.level) \($0.message) \($0.fields.sorted { $0.key < $1.key })" }.joined(
            separator: "\n")
    }
}

/// An `OAuthServer` with its fakes, set up as the TypeScript flow tests set up theirs.
struct Harness {
    static let base = "https://mcp.example.com"
    static let resource = "\(base)/mcp"
    static let claude = "https://claude.ai/api/mcp/auth_callback"
    static let key = Data(0..<32)
    static let verifier = String(repeating: "v", count: 43)
    static let challenge = TokenHash.sha256(verifier)

    let clock = TestClock()
    let icloud = FakeICloud()
    let logs = LogRecorder()
    let server: OAuthServer

    init(
        key: Data = Harness.key,
        extraRedirectURIs: [String] = [],
        allowedAppleIDs: [String] = [],
        refreshTokenLifetimeSeconds: Int = 30 * 86_400
    ) throws {
        server = try OAuthServer(
            configuration: OAuthConfiguration(
                publicURL: Self.base,
                tokenKey: key,
                extraRedirectURIs: extraRedirectURIs,
                refreshTokenLifetimeSeconds: refreshTokenLifetimeSeconds,
                allowedAppleIDs: allowedAppleIDs
            ),
            verifier: icloud,
            failureLimiter: FakeFailureLimiter(clock: clock),
            attemptLimiter: FakeAttemptLimiter(clock: clock),
            logger: logs,
            now: { [clock] in clock.now }
        )
    }

    // MARK: Requests

    func get(_ path: String, query: [(String, String)] = [], ip: String = "127.0.0.1") async -> OAuthResponse?
    {
        await server.handle(OAuthRequest(method: "GET", path: path, query: Self.encode(query), clientKey: ip))
    }

    func post(
        _ path: String,
        form: [(String, String)],
        headers: [(name: String, value: String)] = [],
        ip: String = "127.0.0.1"
    ) async -> OAuthResponse? {
        await server.handle(
            OAuthRequest(
                method: "POST",
                path: path,
                headers: headers + [(name: "Content-Type", value: "application/x-www-form-urlencoded")],
                body: Data(Self.encode(form).utf8),
                clientKey: ip
            )
        )
    }

    func post(_ path: String, json: Any, ip: String = "127.0.0.1") async throws -> OAuthResponse? {
        await server.handle(
            OAuthRequest(
                method: "POST",
                path: path,
                headers: [(name: "Content-Type", value: "application/json")],
                body: try JSONSerialization.data(withJSONObject: json),
                clientKey: ip
            )
        )
    }

    static func encode(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func escape(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        return fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
    }

    // MARK: The flow

    struct Missing: Error, CustomStringConvertible {
        var description: String
    }

    func register(_ redirectURIs: [String] = [Harness.claude], name: String? = "Claude") async throws
        -> OAuthResponse
    {
        var body: [String: Any] = ["redirect_uris": redirectURIs, "token_endpoint_auth_method": "none"]
        body["client_name"] = name
        guard let response = try await post("/register", json: body) else {
            throw Missing(description: "/register")
        }
        return response
    }

    func clientID(_ redirectURIs: [String] = [Harness.claude]) async throws -> String {
        try Self.json(try await register(redirectURIs), "client_id")
    }

    func authorizeQuery(_ client: String, _ changes: [String: String?] = [:]) -> [(String, String)] {
        var fields: [(String, String?)] = [
            ("response_type", "code"), ("client_id", client), ("redirect_uri", Self.claude),
            ("code_challenge", Self.challenge), ("code_challenge_method", "S256"), ("state", "xyz"),
            ("resource", Self.resource),
        ]
        for (name, value) in changes {
            if let index = fields.firstIndex(where: { $0.0 == name }) {
                fields[index].1 = value
            } else {
                fields.append((name, value))
            }
        }
        return fields.compactMap { field in field.1.map { (field.0, $0) } }
    }

    func authorize(_ client: String, _ changes: [String: String?] = [:], ip: String = "127.0.0.1")
        async throws
        -> OAuthResponse
    {
        guard let response = await get("/authorize", query: authorizeQuery(client, changes), ip: ip) else {
            throw Missing(description: "/authorize")
        }
        return response
    }

    func login(
        _ sealedRequest: String,
        appleID: String = FakeICloud.appleID,
        password: String = FakeICloud.password,
        ip: String = "127.0.0.1"
    ) async throws -> OAuthResponse {
        let form = [("request", sealedRequest), ("apple_id", appleID), ("app_password", password)]
        guard let response = await post("/login", form: form, ip: ip) else {
            throw Missing(description: "/login")
        }
        return response
    }

    struct SignIn {
        var client: String
        var page: OAuthResponse
        var login: OAuthResponse
    }

    func signIn(appleID: String = FakeICloud.appleID, password: String = FakeICloud.password) async throws
        -> SignIn
    {
        let client = try await clientID()
        let page = try await authorize(client)
        let login = try await login(try Self.hiddenRequest(page), appleID: appleID, password: password)
        return SignIn(client: client, page: page, login: login)
    }

    struct Issued {
        var client: String
        var code: String
        var response: OAuthResponse
    }

    func token(_ form: [(String, String)], headers: [(name: String, value: String)] = []) async throws
        -> OAuthResponse
    {
        guard let response = await post("/token", form: form, headers: headers) else {
            throw Missing(description: "/token")
        }
        return response
    }

    func tokens() async throws -> Issued {
        let signedIn = try await signIn()
        let code = try Self.locationParameter(signedIn.login, "code")
        let response = try await token([
            ("grant_type", "authorization_code"), ("client_id", signedIn.client), ("code", code),
            ("code_verifier", Self.verifier), ("redirect_uri", Self.claude), ("resource", Self.resource),
        ])
        return Issued(client: signedIn.client, code: code, response: response)
    }

    func refresh(_ client: String, _ token: String) async throws -> OAuthResponse {
        try await self.token([
            ("grant_type", "refresh_token"), ("client_id", client), ("refresh_token", token),
        ])
    }

    // MARK: Reading responses

    /// The sealed request hidden in the sign-in form.
    static func hiddenRequest(_ page: OAuthResponse) throws -> String {
        guard let match = page.text.firstMatch(of: /name="request" value="([^"]+)"/) else {
            throw Missing(description: "no request field in \(page.status)")
        }
        return String(match.1)
    }

    static func json(_ response: OAuthResponse, _ field: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        guard let value = object?[field] as? String else {
            throw Missing(description: "no \(field) in \(response.status) \(response.text.prefix(200))")
        }
        return value
    }

    static func jsonNumber(_ response: OAuthResponse, _ field: String) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        guard let value = object?[field] as? Int else { throw Missing(description: "no \(field)") }
        return value
    }

    /// A query parameter of the `Location` header, decoded.
    static func locationParameter(_ response: OAuthResponse, _ name: String) throws -> String {
        guard let location = response.header("Location"), let components = URLComponents(string: location)
        else {
            throw Missing(description: "no Location in \(response.status)")
        }
        // URLComponents leaves `+` alone; in a query written by a form it is a space.
        let items = components.percentEncodedQueryItems ?? []
        guard let value = items.first(where: { $0.name == name })?.value else {
            throw Missing(description: "no \(name) in \(location.prefix(200))")
        }
        return value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
    }

    static func locationWithoutQuery(_ response: OAuthResponse) -> String? {
        response.header("Location").map { String($0.prefix { $0 != "?" }) }
    }
}
