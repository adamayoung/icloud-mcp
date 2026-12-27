import Foundation
import Hummingbird
import HummingbirdTesting
import TestSupport
import Testing

@testable import App

@Suite struct AppTests {
    let application = Application(router: makeRouter())

    @Test func healthzAnswersLikeTheTypeScriptServer() async throws {
        try await application.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "application/json; charset=utf-8")
                #expect(
                    String(buffer: response.body) == #"{"status":"ok","version":"\#(ServerVersion.current)"}"#
                )
            }
        }
    }

    @Test func healthzNamesTheCommitTheImageWasBuiltFrom() async throws {
        let commit = "0123456789abcdef0123456789abcdef01234567"
        let application = Application(router: makeRouter(commit: commit))
        try await application.test(.router) { client in
            try await client.execute(uri: "/healthz", method: .get) { response in
                #expect(
                    String(buffer: response.body)
                        == #"{"status":"ok","version":"\#(ServerVersion.current)","commit":"\#(commit)"}"#
                )
            }
        }
    }

    @Test func onlyAHexCommitIsReported() {
        #expect(buildCommit(["BUILD_COMMIT": "46bc842"]) == "46bc842")
        #expect(buildCommit([:]) == nil)
        #expect(buildCommit(["BUILD_COMMIT": ""]) == nil)
        #expect(buildCommit(["BUILD_COMMIT": #"46bc842","x":"y"#]) == nil)
    }

    @Test func nothingElseIsServedYet() async throws {
        try await application.test(.router) { client in
            for (uri, method) in [("/", HTTPRequest.Method.get), ("/mcp", .post), ("/healthz", .post)] {
                try await client.execute(uri: uri, method: method) { response in
                    #expect(response.status == .notFound || response.status == .methodNotAllowed)
                }
            }
        }
    }

    /// Both servers report the repo's one version until cutover.
    @Test func versionMatchesPackageJSON() throws {
        struct Package: Decodable { var version: String }
        let data = try Data(contentsOf: RepoPaths.repoRoot.appending(path: "package.json"))
        #expect(try JSONDecoder().decode(Package.self, from: data).version == ServerVersion.current)
    }

    @Test func serverIsNamed() {
        #expect(App.name == "icloud-mcp")
    }
}
