import Foundation
import HTTPTypes
import Hummingbird
import JSONKit
import ServerSupport

/// The server's version, shown by `/healthz`. It tracks `version` in the repo's `package.json`
/// while both servers exist; a test fails when they differ.
enum ServerVersion {
    static let current = "0.1.0"
}

/// What the server knows about a request besides its bytes.
struct EdgeContext: RequestContext {
    var coreContext: CoreRequestContextStorage
    /// The address at the other end of the connection, which may be a proxy.
    let peer: String?

    init(source: ApplicationRequestContextSource) {
        coreContext = CoreRequestContextStorage(source: source)
        peer = source.channel.remoteAddress?.ipAddress
    }
}

/// Routes that come from somewhere else, such as the sign-in server.
struct ExtraRoutes: Sendable {
    /// Cheap, and asked before the body is read.
    var handles: @Sendable (_ path: String) -> Bool
    var respond: @Sendable (_ request: Request, _ address: String) async -> Response
}

/// Every route the server answers, and the one log line each request gets.
struct Endpoints: HTTPResponder {
    let trustedProxy: ServerConfig.TrustedProxy
    let hostCheck: HostCheck
    let mcp: MCPEndpoint
    let signIn: ExtraRoutes?
    let logger: ServerLogger

    func respond(to request: Request, context: EdgeContext) async -> Response {
        let started = ContinuousClock.now
        let address = trustedProxy.clientAddress(
            peer: context.peer, forwardedFor: request.headers[.xForwardedFor])
        // The path only: a query can hold an authorization code.
        let path = request.uri.string.prefix { $0 != "?" && $0 != "#" }
        let response = await route(request, String(path), address)
        // Never headers or bodies.
        logger.info(
            "request",
            [
                "method": .string(request.method.rawValue), "path": .string(String(path)),
                "status": .int(response.status.code),
                "ms": .int(Int((ContinuousClock.now - started) / .milliseconds(1))),
                "ip": .string(address),
            ])
        return response
    }

    private func route(_ request: Request, _ path: String, _ address: String) async -> Response {
        if let signIn, signIn.handles(path) { return await signIn.respond(request, address) }
        // As Express matched them: any case, with or without a slash at the end.
        switch path.lowercased() {
        case "/healthz", "/healthz/":
            if request.method == .get || request.method == .head { return Self.health }
        case "/mcp", "/mcp/":
            if let refusal = hostCheck.refusal(of: request.head.authority) { return refusal }
            return await mcp.respond(to: request, from: address)
        default:
            break
        }
        return .json(.notFound, ["error": "Not found"])
    }

    /// The JSON the App Service health check and the availability test read.
    private static var health: Response {
        .json(.ok, ["status": "ok", "version": .string(ServerVersion.current)])
    }
}

/// Refuses requests whose `Host` isn't on the list, which stops a web page from reaching the server
/// through a name it controls (DNS rebinding). Ports are ignored.
struct HostCheck: Sendable {
    /// Lower case. Empty allows any.
    let allowed: [String]

    func refusal(of host: String?) -> Response? {
        guard !allowed.isEmpty else { return nil }
        guard let host, !host.isEmpty else { return .rpcError(.forbidden, -32000, "Missing Host header") }
        guard let name = URL(string: "http://\(host)")?.host(percentEncoded: false)?.lowercased() else {
            return .rpcError(.forbidden, -32000, "Invalid Host header")
        }
        return allowed.contains(name) ? nil : .rpcError(.forbidden, -32000, "Invalid Host: \(name)")
    }
}
