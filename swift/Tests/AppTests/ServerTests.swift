import Crypto
import Foundation
import HTTPTypes
import Hummingbird
import ICloudCore
import JSONKit
import ServerSupport
import TestSupport
import Testing

@testable import App

private let list: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]

@Suite struct RouteTests {
    @Test(arguments: ["/healthz", "/healthz/", "/healthz?probe=1"])
    func healthzAnswersLikeTheTypeScriptServer(path: String) async throws {
        let answer = try await TestServer().send(.get, path)
        #expect(answer.status == 200)
        #expect(answer.headers[.contentType] == "application/json; charset=utf-8")
        #expect(answer.text == #"{"status":"ok","version":"\#(ServerVersion.current)"}"#)
    }

    @Test func healthzNamesTheCommitTheImageWasBuiltFrom() async throws {
        let answer = try await TestServer(["BUILD_COMMIT": "0123abc"]).send(.get, "/healthz")
        #expect(
            answer.text == #"{"status":"ok","version":"\#(ServerVersion.current)","commit":"0123abc"}"#)
    }

    @Test func anythingElseIsNotFound() async throws {
        let server = try TestServer()
        for (path, method) in [("/", HTTPRequest.Method.get), ("/healthz", .post), ("/mcp/more", .post)] {
            let answer = try await server.send(method, path)
            #expect(answer.status == 404)
            #expect(answer.text == #"{"error":"Not found"}"#)
        }
    }

    /// Both servers report the repo's one version until cutover.
    @Test func versionMatchesPackageJSON() throws {
        struct Package: Decodable { var version: String }
        let data = try Data(contentsOf: RepoPaths.repoRoot.appending(path: "package.json"))
        #expect(try JSONDecoder().decode(Package.self, from: data).version == ServerVersion.current)
    }

    @Test func aRequestIsLoggedWithoutItsQuery() async throws {
        let server = try TestServer()
        _ = try await server.send(.get, "/callback?code=secret", headers: [.xForwardedFor: "203.0.113.7"])
        let line = try #require(server.log.entries("request").first)
        #expect(line["path"] == "/callback")
        #expect(line["method"] == "GET")
        #expect(line["status"] == 404)
        #expect(line["ip"] == "203.0.113.7")
        #expect(!server.log.text.contains("secret"))
    }
}

@Suite struct AuthenticationTests {
    @Test func withoutCredentialsTheAnswerSaysHowToSignIn() async throws {
        let basic = try await TestServer().post(list, authorization: nil)
        #expect(basic.status == 401)
        #expect(basic.headers[.wwwAuthenticate] == #"Basic realm="icloud-mcp", charset="UTF-8""#)
        #expect(
            basic.text
                == #"{"jsonrpc":"2.0","error":{"code":-32001,"message":"Authentication required"},"id":null}"#
        )

        let oauth = try await TestServer(ServerConfigTests.signIn).post(list, authorization: nil)
        #expect(oauth.status == 401)
        #expect(
            oauth.headers[.wwwAuthenticate]
                == #"Bearer resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp""#
        )
    }

    @Test(arguments: [
        ("me@icloud.com:pass", "me@icloud.com", "pass"),
        ("me@icloud.com:pa:ss", "me@icloud.com", "pa:ss"),
        (" me@icloud.com :pass", "me@icloud.com", "pass"),
    ])
    func readsBasicCredentials(text: String, appleID: String, password: String) throws {
        let header = "bAsIc  " + Data(text.utf8).base64EncodedString()
        let credentials = try #require(Authenticator.basicCredentials(header))
        #expect(credentials.appleID == appleID)
        #expect(credentials.appPassword == password)
    }

    @Test(arguments: ["Basic", "Basic !!!", "Basic YQ", "Basic YQ==", "Basic Og==", "Bearer abc", "Digest x"])
    func refusesOtherHeaders(header: String) {
        #expect(Authenticator.basicCredentials(header) == nil)
    }

    @Test func aTokenStandsForTheCredentialsItHolds() async throws {
        let server = try TestServer(ServerConfigTests.signIn)
        let good = try await server.call("edge_whoami", authorization: TestServer.token())
        #expect(good.json["result"]?["structuredContent"]?["appleId"] == "token@icloud.com")

        let bad = try await server.call("edge_whoami", authorization: "Bearer forged")
        #expect(bad.status == 401)
        #expect(
            bad.headers[.wwwAuthenticate]
                == #"Bearer error="invalid_token", resource_metadata="https://mcp.example.com/.well-known/oauth-protected-resource/mcp""#
        )
        #expect(!server.log.text.contains("forged"))
        let old = try await server.call("edge_whoami", authorization: TestServer.token(expiresIn: -1))
        #expect(old.status == 401)
    }

    @Test func onlyListedAppleIDsMayCall() async throws {
        let server = try TestServer(
            ServerConfigTests.signIn.merging(["ALLOWED_APPLE_IDS": "me@icloud.com"]) { $1 })
        #expect(try await server.post(list, authorization: TestServer.basic("ME@icloud.com")).status == 200)
        for other in [TestServer.basic("you@icloud.com"), try TestServer.token()] {
            let answer = try await server.post(list, authorization: other)
            #expect(answer.status == 403)
            #expect(answer.errorCode == -32003)
        }
    }

    @Test func malformedCredentialsBlockTheirAddressOnly() async throws {
        let server = try TestServer(["AUTH_FAILURE_LIMIT": "2"])
        for _ in 1...2 { #expect(try await server.post(list, authorization: "Basic !!!").status == 401) }
        let blocked = try await server.post(list)
        #expect(blocked.status == 429)
        #expect(blocked.errorCode == -32029)
        let wait = try #require(blocked.headers[.retryAfter].flatMap(Int.init))
        #expect((1...900).contains(wait))
        #expect(try await server.post(list, from: "203.0.113.8").status == 200)
        // Asking without credentials is how clients start, and never counts.
        for _ in 1...3 {
            #expect(try await server.post(list, authorization: nil, from: "203.0.113.9").status == 401)
        }
    }

    @Test func passwordsICloudRejectsCount() async throws {
        let server = try TestServer(ServerConfigTests.signIn.merging(["AUTH_FAILURE_LIMIT": "2"]) { $1 })
        for index in 1...2 {
            let answer = try await server.call(
                "edge_rejected", authorization: TestServer.basic("me@icloud.com", "wrong-\(index)"))
            #expect(answer.json["result"]?["isError"] == true)
        }
        #expect(try await server.post(list).status == 429)
        #expect(server.log.entries("upstream auth failure reported").first?["scheme"] == "basic")

        // A token's password was right once, and hosted clients share addresses.
        for _ in 1...3 {
            _ = try await server.call("edge_rejected", authorization: TestServer.token(), from: "203.0.113.8")
        }
        #expect(try await server.post(list, from: "203.0.113.8").status == 200)
    }

    @Test func differentPasswordsOneAfterTheOtherAreFine() async throws {
        let server = try TestServer(["AUTH_FAILURE_LIMIT": "2"])
        for index in 1...6 {
            let authorization = TestServer.basic("me@icloud.com", "password-\(index)")
            #expect(try await server.call("edge_whoami", authorization: authorization).status == 200)
        }
    }

    @Test func credentialsNeverReachTheLog() async throws {
        let server = try TestServer(ServerConfigTests.signIn)
        _ = try await server.call("edge_whoami")
        _ = try await server.call("edge_rejected")
        _ = try await server.call("edge_whoami", authorization: TestServer.token())
        _ = try await server.post(text: #"{"me@icloud.com"#)
        for secret in [TestServer.password, "me@icloud.com", "token@icloud.com", "token-password", "Basic "] {
            #expect(!server.log.text.contains(secret))
        }
    }
}

@Suite struct SignInTests {
    private let server: TestServer

    init() throws {
        server = try TestServer(ServerConfigTests.signIn.merging(["AUTH_FAILURE_LIMIT": "2"]) { $1 })
    }

    @Test func servesItsRoutesOnlyWhenItIsOn() async throws {
        let path = "/.well-known/oauth-protected-resource/mcp"
        let answer = try await server.send(.get, path)
        #expect(answer.status == 200)
        #expect(answer.json["resource"] == "https://mcp.example.com/mcp")
        #expect(try await TestServer().send(.get, path).status == 404)
        // A method that /login doesn't take is like any unknown path.
        #expect(try await server.send(.get, "/login").text == #"{"error":"Not found"}"#)
    }

    @Test func signsInFromTheFormToATool() async throws {
        let client = try await register()
        let verifier = "a-code-verifier-that-is-at-least-43-characters-long"
        let page = try await server.send(
            .get,
            "/authorize?"
                + form([
                    "client_id": client, "redirect_uri": Self.callback, "response_type": "code", "state": "s",
                    "code_challenge_method": "S256",
                    "code_challenge": Base64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8)))),
                ]))
        #expect(page.status == 200)
        let request = try #require(page.text.firstMatch(of: /name="request" value="([^"]+)"/)?.1)

        let done = try await login(String(request), "right-password", from: "203.0.113.7")
        #expect(done.status == 303)
        let location = try #require(done.headers[.location].flatMap(URLComponents.init(string:)))
        let code = try #require(location.queryItems?.first { $0.name == "code" }?.value)
        let tokens = try await post(
            "/token",
            [
                "grant_type": "authorization_code", "code": code, "client_id": client,
                "redirect_uri": Self.callback, "code_verifier": verifier,
            ])
        let token = try #require(tokens.json["access_token"]?.stringValue)
        let answer = try await server.call("edge_whoami", authorization: "Bearer \(token)")
        #expect(answer.json["result"]?["structuredContent"]?["appleId"] == "me@icloud.com")

        for secret in ["right-password", "me@icloud.com", code, token] {
            #expect(!server.log.text.contains(secret))
        }

        // Wrong passwords on the page and on /mcp share one limit.
        for _ in 1...2 {
            _ = try await login(String(request), "wrong", from: "203.0.113.9")
        }
        #expect(try await server.post(list, from: "203.0.113.9").status == 429)
    }

    @Test func aBodyTooLargeIsRefusedByTheEndpoint() async throws {
        let headers: HTTPFields = [.contentType: "application/json"]
        let big = String(repeating: "x", count: 500_000)
        #expect(try await server.send(.post, "/register", headers: headers, body: big).status == 413)
    }

    private static let callback = "http://localhost:4000/callback"

    private func register() async throws -> String {
        let body: JSON = [
            "client_name": "Claude", "redirect_uris": [.string(Self.callback)],
            "token_endpoint_auth_method": "none",
        ]
        let answer = try await server.send(
            .post, "/register", headers: [.contentType: "application/json"], body: body.text)
        #expect(answer.status == 201)
        return try #require(answer.json["client_id"]?.stringValue)
    }

    private func login(
        _ request: String, _ password: String, from address: String
    ) async throws -> TestServer.Answer {
        try await post(
            "/login", ["request": request, "apple_id": "me@icloud.com", "app_password": password],
            from: address)
    }

    private func post(
        _ path: String, _ fields: [String: String], from address: String = "203.0.113.7"
    ) async throws -> TestServer.Answer {
        let headers: HTTPFields = [
            .contentType: "application/x-www-form-urlencoded", .xForwardedFor: address,
        ]
        return try await server.send(.post, path, headers: headers, body: form(fields))
    }

    private func form(_ fields: [String: String]) -> String {
        fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
        }.joined(separator: "&")
    }
}

@Suite struct MCPEndpointTests {
    @Test func onlyPostIsAllowed() async throws {
        let server = try TestServer()
        for method in [HTTPRequest.Method.get, .delete, .put] {
            let answer = try await server.send(method, "/mcp")
            #expect(answer.status == 405)
            #expect(answer.headers[.allow] == "POST")
            #expect(answer.errorCode == -32000)
        }
    }

    @Test(arguments: ["2025-11-25", "2025-06-18", "2025-03-26"])
    func initializesTheEarlierRevisions(version: String) async throws {
        let answer = try await TestServer().post([
            "jsonrpc": "2.0", "id": "a", "method": "initialize",
            "params": [
                "protocolVersion": .string(version), "capabilities": [:],
                "clientInfo": ["name": "test", "version": "1"],
            ],
        ])
        #expect(answer.status == 200)
        #expect(answer.headers[.contentType]?.hasPrefix("application/json") == true)
        #expect(answer.json["id"] == "a")
        #expect(answer.json["result"]?["protocolVersion"] == .string(version))
        #expect(answer.json["result"]?["serverInfo"]?["name"] == "icloud-mcp")
        #expect(answer.json["result"]?["capabilities"] == ["tools": [:]])
        #expect(answer.json["result"]?["instructions"] == .string(MCPEndpoint.instructions))
    }

    @Test func listsAndCallsToolsWithoutASession() async throws {
        let server = try TestServer()
        let tools = try await server.post(list).json["result"]?["tools"]?.arrayValue
        #expect(tools?.compactMap { $0["name"] } == ["edge_whoami", "edge_rejected", "edge_write"])
        // Each request acts for its own caller.
        for appleID in ["me@icloud.com", "you@icloud.com"] {
            let answer = try await server.call("edge_whoami", authorization: TestServer.basic(appleID))
            #expect(answer.json["result"]?["structuredContent"]?["appleId"] == .string(appleID))
        }
    }

    @Test func answersTheStatelessRevision() async throws {
        let server = try TestServer()
        let found = try await server.postStateless("server/discover")
        #expect(found.status == 200)
        #expect(found.json["result"]?["supportedVersions"] == ["2026-07-28"])
        #expect(try await server.postStateless("tools/list").json["result"]?["tools"]?.arrayValue?.count == 3)
        let called = try await server.postStateless("tools/call", ["name": "edge_whoami", "arguments": [:]])
        #expect(called.json["result"]?["structuredContent"]?["appleId"] == "me@icloud.com")
    }

    /// It would hold a stream open for as long as the client likes.
    @Test func subscriptionsAreRefused() async throws {
        let answer = try await TestServer().postStateless("subscriptions/listen", id: 7)
        #expect(answer.status == 404)
        #expect(answer.errorCode == -32601)
        #expect(answer.json["id"] == 7)
    }

    @Test func notificationsAreAccepted() async throws {
        let answer = try await TestServer().post(["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(answer.status == 202)
        #expect(answer.text.isEmpty)
    }

    @Test func confirmTokensWorkAcrossRequestsForTheirOwnAccountOnly() async throws {
        let server = try TestServer()
        let preview = try await server.call("edge_write").json["result"]?["structuredContent"]
        let token = try #require(preview?["confirmToken"])
        let arguments: JSONObject = ["confirmToken": token]

        let stolen = try await server.call(
            "edge_write", arguments, authorization: TestServer.basic("you@icloud.com"))
        #expect(stolen.json["result"]?["isError"] == true)
        let done = try await server.call("edge_write", arguments)
        #expect(done.json["result"]?["structuredContent"]?["done"] == true)
        let again = try await server.call("edge_write", arguments)
        #expect(again.json["result"]?["isError"] == true)
        #expect(server.log.entries("audit").count == 1)
    }

    @Test func callsAreLimitedPerAccount() async throws {
        let server = try TestServer(["READ_CALLS_PER_MINUTE": "2"])
        for _ in 1...2 { _ = try await server.call("edge_whoami") }
        #expect(try await server.call("edge_whoami").json["result"]?["isError"] == true)
        let other = try await server.call("edge_whoami", authorization: TestServer.basic("you@icloud.com"))
        #expect(other.json["result"]?["isError"] == nil)
    }

    @Test func badBodiesAreRefused() async throws {
        let server = try TestServer()
        let broken = try await server.post(text: "{nope")
        #expect(broken.status == 400)
        #expect(
            broken.text == #"{"jsonrpc":"2.0","error":{"code":-32700,"message":"Parse error"},"id":null}"#)
        #expect(try await server.post(text: "{}", type: "text/plain").status == 415)

        let big = try await server.post(text: String(repeating: " ", count: MCPEndpoint.maxBodyBytes + 1))
        #expect(big.status == 413)
        #expect(big.errorCode == -32700)
        // Nobody without credentials gets as far as sending a body.
        #expect(try await server.post(text: "{nope", authorization: nil).status == 401)
    }

}

@Suite struct HostCheckTests {
    @Test(arguments: [
        (Optional("mcp.example.com"), String?.none), ("MCP.example.com:8080", nil),
        ("evil.example.com:80", "Invalid Host: evil.example.com"), (String?.none, "Missing Host header"),
    ])
    func refusesOtherHosts(host: String?, message: String?) async throws {
        let refusal = HostCheck(allowed: ["mcp.example.com"]).refusal(of: host)
        #expect((refusal == nil) == (message == nil))
        guard let refusal, let message else { return }
        #expect(refusal.status == .forbidden)
        let expected = Response.rpcError(.forbidden, -32000, message)
        #expect(refusal.body.contentLength == expected.body.contentLength)
    }

    @Test func anEmptyListAllowsAny() {
        #expect(HostCheck(allowed: []).refusal(of: nil) == nil)
    }
}
