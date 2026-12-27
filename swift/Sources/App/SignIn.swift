import Foundation
import HTTPTypes
import Hummingbird
import ICloudCore
import JSONKit
import NIOCore
import OAuthServer
import ServerSupport

/// Connects the sign-in server, which knows no HTTP framework, to this one: its pages and endpoints,
/// and the access tokens `/mcp` accepts.
struct SignIn: Sendable {
    let server: OAuthServer

    /// Who an access token stands for. Nil when it is forged, expired or for something else.
    func caller(_ token: String) -> (credentials: AppleCredentials, client: CallerClient)? {
        guard let credentials = server.credentials(forAccessToken: token) else { return nil }
        let client = server.client(forAccessToken: token)
        return (credentials, client.map { .oauth(id: $0.id, name: $0.name) } ?? .unknown)
    }

    /// Nil when the request is for some other part of the server.
    func respond(to request: Request, path: String, from address: String) async -> Response? {
        guard server.handles(path: path) else { return nil }
        var request = request
        // Each endpoint has its own limit and its own way to say so. One byte too many is enough for it
        // to notice.
        let body: Data
        do {
            body = try await request.collectPrefix(OAuthServer.maxBodyBytes + 1)
        } catch {
            return .json(.badRequest, ["error": "invalid_request"])
        }
        let query = request.uri.string.split(separator: "?", maxSplits: 1).dropFirst().first ?? ""
        let answer = await server.handle(
            OAuthRequest(
                method: request.method.rawValue.uppercased(),
                path: path,
                query: String(query),
                headers: request.headers.map { (name: $0.name.rawName, value: $0.value) },
                body: body,
                clientKey: address
            ))
        return answer.map(Response.init)
    }
}

extension Request {
    /// The body's first bytes. What follows them is read and dropped when the request is answered.
    fileprivate mutating func collectPrefix(_ limit: Int) async throws -> Data {
        var collected = Data()
        for try await buffer in body {
            collected.append(contentsOf: buffer.readableBytesView.prefix(limit - collected.count))
            if collected.count >= limit { break }
        }
        return collected
    }
}

extension Response {
    fileprivate init(_ answer: OAuthResponse) {
        var headers = HTTPFields()
        for (name, value) in answer.headers {
            if let name = HTTPField.Name(name) { headers.append(HTTPField(name: name, value: value)) }
        }
        self.init(
            status: .init(code: answer.status),
            headers: headers,
            body: ResponseBody(byteBuffer: ByteBuffer(bytes: answer.body))
        )
    }
}

/// The failed sign-in limit of `/mcp`, for the sign-in page.
struct SignInFailures: SignInFailureLimiting {
    let limiter: FailedAuthLimiter

    func retryAfter(_ key: String) -> Duration? { limiter.retryAfter(key).map { .seconds($0) } }

    func recordFailure(_ key: String) { limiter.recordFailure(key) }

    func begin(_ key: String, _ credentials: AppleCredentials) -> SignInAttempt {
        switch limiter.begin(key, appleID: credentials.appleID, appPassword: credentials.appPassword) {
        case .allowed(let hold): .allowed(release: { hold.release() })
        case .refused(let wait): .refused(retryAfter: .seconds(wait))
        }
    }
}

/// The per-account limit, for attempts on the sign-in page.
struct SignInAttempts: SignInAttemptLimiting {
    let limiter: ToolCallLimiter

    func take(appleID: String) -> Duration? {
        limiter.take(appleID: appleID, kind: .login).map { .seconds($0.retryAfter) }
    }
}

struct SignInLog: OAuthLogging {
    let logger: ServerLogger

    func log(_ level: OAuthLogLevel, _ message: String, _ fields: [String: String]) {
        let level: ServerLogger.Level =
            switch level {
            case .info: .info
            case .warn: .warn
            case .error: .error
            }
        var labels = JSONObject()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) { labels[name] = .string(value) }
        logger.log(level, message, labels)
    }
}
