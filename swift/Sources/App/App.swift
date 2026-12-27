import Foundation
import Hummingbird

/// The HTTP edge of the server and the only target that may import the HTTP framework.
///
/// So far it is an empty server: it answers `/healthz` and nothing else. The MCP endpoint, sign-in
/// and middleware arrive with the server core. Until cutover the TypeScript server in `src/` is the
/// one in production; this one is deployed to staging only.
@main
enum App {
    static let name = "icloud-mcp"

    static func main() async throws {
        let environment = ProcessInfo.processInfo.environment
        let host = environment["HOST"] ?? "0.0.0.0"
        let port = environment["PORT"].flatMap(Int.init) ?? 3000

        let application = Application(
            router: makeRouter(commit: buildCommit(environment)),
            configuration: ApplicationConfiguration(address: .hostname(host, port: port), serverName: nil)
        )
        // Stops accepting connections and finishes open requests on SIGTERM and SIGINT.
        try await application.runService()
    }
}
