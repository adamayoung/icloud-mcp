import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import ICloudCore
import JSONKit
import MCPToolKit
import NIOCore
import OAuthServer
import ServerSupport
import Synchronization

@testable import App

/// The whole server without a socket, with a few tools that don't need iCloud.
struct TestServer {
    static let password = "abcd-efgh:ijkl-mnop"
    static let protocolVersion = "2026-07-28"

    let log = Log()
    let endpoints: Endpoints

    init(_ environment: [String: String] = [:], verifier: any CredentialVerifying = FakeCheck()) throws {
        // Behind one proxy, so that a test can choose the client's address.
        let settings = ["TRUST_PROXY": "1"].merging(environment) { $1 }
        endpoints = try makeEndpoints(
            ServerConfig(environment: settings),
            verifier: verifier,
            registry: ToolRegistry([EdgeTools()]),
            logger: ServerLogger(level: .debug, sink: log.add)
        )
    }

    struct Answer {
        let status: Int
        let headers: HTTPFields
        let text: String
        var json: JSON { (try? JSON(parsing: Data(text.utf8))) ?? .null }
        var errorCode: JSON? { json["error"]?["code"] }
    }

    func send(
        _ method: HTTPRequest.Method, _ path: String, headers: HTTPFields = [:], body: String? = nil
    ) async throws -> Answer {
        try await Application(responder: endpoints).test(.router) { client in
            try await client.execute(
                uri: path, method: method, headers: headers, body: body.map(ByteBuffer.init(string:))
            ) { response in
                Answer(
                    status: response.status.code, headers: response.headers,
                    text: String(buffer: response.body))
            }
        }
    }

    /// Posts one message as a client of the 2025 revisions does.
    func post(
        _ body: JSON,
        authorization: String? = Self.basic("me@icloud.com"),
        from address: String = "203.0.113.7"
    ) async throws -> Answer {
        try await post(text: body.text, authorization: authorization, from: address)
    }

    func post(
        text: String,
        authorization: String? = Self.basic("me@icloud.com"),
        from address: String = "203.0.113.7",
        type: String = "application/json",
        headers more: HTTPFields = [:]
    ) async throws -> Answer {
        var headers: HTTPFields = [.contentType: type, .accept: "application/json, text/event-stream"]
        headers[.authorization] = authorization
        headers[.xForwardedFor] = address
        for field in more { headers[field.name] = field.value }
        return try await send(.post, "/mcp", headers: headers, body: text)
    }

    func call(
        _ tool: String, _ arguments: JSONObject = [:],
        authorization: String? = Self.basic("me@icloud.com"), from address: String = "203.0.113.7"
    ) async throws -> Answer {
        try await post(
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": .string(tool), "arguments": .object(arguments)],
            ],
            authorization: authorization, from: address)
    }

    /// Posts one message as a client of 2026-07-28 does: it says its version in the message and headers.
    func postStateless(_ method: String, id: JSON = 1, _ params: JSONObject = [:]) async throws -> Answer {
        var params = params
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": .string(Self.protocolVersion),
            "io.modelcontextprotocol/clientInfo": ["name": "test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        let body: JSON = [
            "jsonrpc": "2.0", "id": id, "method": .string(method), "params": .object(params),
        ]
        var headers: HTTPFields = [.mcpProtocolVersion: Self.protocolVersion]
        headers[.named("Mcp-Method")] = method
        if let name = params["name"]?.stringValue { headers[.named("Mcp-Name")] = name }
        return try await post(text: body.text, headers: headers)
    }

    /// An access token as the sign-in server hands them out.
    static func token(expiresIn seconds: Int = 600) throws -> String {
        let expiry = Int(Date().timeIntervalSince1970) + seconds
        let holds: JSON = [
            "cid": "client", "n": "Claude", "exp": .int(expiry), "sub": "token@icloud.com",
            "pwd": "token-password",
        ]
        return "Bearer "
            + (try TokenSealer(key: ServerConfigTests.key).seal(.access, json: Data(holds.text.utf8)))
    }

    static func basic(_ appleID: String, _ password: String = Self.password) -> String {
        "Basic " + Data("\(appleID):\(password)".utf8).base64EncodedString()
    }

    final class Log: Sendable {
        private let lines = Mutex<[String]>([])
        func add(_ line: String) { lines.withLock { $0.append(line) } }
        var text: String { lines.withLock { $0.joined(separator: "\n") } }
        func entries(_ message: String) -> [JSON] {
            lines.withLock { $0 }.compactMap { try? JSON(parsing: Data($0.utf8)) }
                .filter { $0["msg"]?.stringValue == message }
        }
    }
}

/// Tools that show what reaches a tool.
struct EdgeTools: ToolModule {
    let name = "edge"

    var tools: [ToolDefinition] {
        [
            .read("edge_whoami", title: "Who", description: "Says who calls.") { _, context in
                .json(["appleId": .string(context.credentials.appleID)])
            },
            .read("edge_rejected", title: "Rejected", description: "iCloud says no.") { _, _ in
                throw ICloudError.authenticationRejected
            },
            .write(
                "edge_write", title: "Write", description: "Changes something.", destructive: false,
                parameters: []
            ) {
                _, context in
                try await context.confirm(
                    plan: { "note" },
                    preview: { ["note": .string($0)] },
                    commit: { _ in ["done": true] },
                    audit: { _, _ in [:] }
                )
            },
        ]
    }
}

/// Accepts one password.
struct FakeCheck: CredentialVerifying {
    func verify(_ credentials: AppleCredentials) async throws -> CredentialVerdict {
        credentials.appPassword == "right-password" ? .ok : .rejected
    }
}
