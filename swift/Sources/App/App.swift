/// The HTTP edge of the server and the only target that may import the HTTP framework.
///
/// It does nothing yet: the routes, middleware, MCP adapter and start-up arrive with the server
/// core. Until then the TypeScript server in `src/` is the one that is deployed.
@main
enum App {
    static let name = "icloud-mcp"

    static func main() {}
}
