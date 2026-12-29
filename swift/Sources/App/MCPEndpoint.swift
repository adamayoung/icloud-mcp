import Foundation
import HTTPTypes
import Hummingbird
import ICloudCore
import JSONKit
import MCP
import MCPToolKit
import NIOCore
import ServerSupport

/// Answers `POST /mcp`, in whichever protocol the client speaks: 2026-07-28, where every request
/// describes itself, or the earlier revisions that start with `initialize`. Both get plain JSON.
///
/// Stateless: every request gets an MCP server and transport of its own, made with that request's
/// credentials and stopped once it is answered.
struct MCPEndpoint: Sendable {
    static let instructions =
        "Access to the iCloud Mail, Calendar and Contacts of the Apple ID in the request credentials. "
        + "Mail is never sent and never permanently deleted. Tools that change anything work "
        + "in two steps: called without confirmToken they only return a preview of exactly what would "
        + "change and a confirmToken. Show the preview to the user and call the same tool again with the "
        + "same arguments plus that confirmToken only once they agree. To follow new mail and calendar "
        + "changes, call account_list_changes and pass back the cursor it returns."

    static let maxBodyBytes = 1_048_576

    let registry: ToolRegistry
    let authenticator: Authenticator
    let callLimiter: ToolCallLimiter
    let confirmer: WriteConfirmer
    let logger: ServerLogger

    func respond(to request: Request, from address: String) async -> Response {
        guard request.method == .post else {
            // No stream to open with GET and no session to end with DELETE.
            return .rpcError(.methodNotAllowed, -32000, "Method not allowed").adding(.allow, "POST")
        }
        switch authenticator.authenticate(request.headers[.authorization], from: address) {
        case .refused(let response):
            return response
        case .accepted(let caller):
            // The place is kept until here even though tools take one of their own: the request may
            // never get as far as a tool.
            defer { caller.hold?.release() }
            return await answer(request, for: caller)
        }
    }

    private func answer(_ request: Request, for caller: Authenticator.Caller) async -> Response {
        var request = request
        let body: Data
        do {
            body = Data(try await request.collectBody(upTo: Self.maxBodyBytes).readableBytesView)
        } catch is NIOTooManyBytesError {
            return .rpcError(.contentTooLarge, -32700, "Request too large")
        } catch {
            return .rpcError(.badRequest, -32700, "Parse error")
        }

        // The SDK refuses other content types, so only a body that claims to be JSON is held to it.
        let type = request.headers[.contentType]?.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
        if type?.lowercased() == "application/json", (try? JSON(parsing: body)) == nil {
            return .rpcError(.badRequest, -32700, "Parse error")
        }

        let message = MessageHead(body, versionHeader: request.headers[.mcpProtocolVersion])
        // The SDK would hold this open as a stream for as long as the client likes. Nothing here ever
        // notifies, and an open stream outlives the token check and holds a sign-in attempt's place.
        if message.method == "subscriptions/listen" {
            return .rpcError(
                message.isStateless ? .notFound : .ok, -32601, "Method not found", id: message.id)
        }

        let logger = logger.adding(["requestId": .string(UUID().uuidString.lowercased())])
        do {
            return try await serve(request, body, message, for: caller, logger)
        } catch {
            logger.error("mcp request failed", ["error": ServerLogger.label(error)])
            return .rpcError(.internalServerError, -32603, "Internal server error")
        }
    }

    private func serve(
        _ request: Request,
        _ body: Data,
        _ message: MessageHead,
        for caller: Authenticator.Caller,
        _ logger: ServerLogger
    ) async throws -> Response {
        let limiter = authenticator.limiter
        let credentials = caller.credentials
        let context = ToolContext(
            credentials: credentials,
            logger: logger,
            client: caller.client,
            confirmations: confirmer.forAccount(credentials.appleID),
            onAuthFailure: {
                logger.warn(
                    "upstream auth failure reported",
                    ["ip": .string(caller.address), "scheme": .string(caller.scheme.rawValue)])
                // A token holds a password iCloud accepted at sign-in, so a rejection now means it was
                // revoked, not guessed. The next token refresh checks it again and fails.
                if caller.scheme == .basic { limiter.recordFailure(caller.address) }
            }
        )
        let server = await registry.makeServer(
            name: App.name,
            version: ServerVersion.current,
            instructions: Self.instructions,
            protocolVersions: message.isStateless ? Version.stateless : Version.handshake,
            context: context,
            limiter: callLimiter,
            willCall: {
                guard caller.scheme == .basic else { return {} }
                let hold = limiter.hold(
                    caller.address, appleID: credentials.appleID, appPassword: credentials.appPassword)
                return { hold.release() }
            }
        )
        let transport = StatelessHTTPServerTransport(
            validators: [
                // `HostCheck` has done this one, for the hosts this server is really called by.
                OriginValidator.disabled,
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
            ],
            keepAliveInterval: nil
        )
        try await server.start(transport: transport)
        // The credentials stay out of what the SDK sees.
        let fields = request.headers.filter { $0.name != .authorization }.map {
            (name: $0.name.rawName, value: $0.value)
        }
        let answer = await transport.handleRequest(
            MCP.HTTPRequest(method: "POST", headerFields: fields, body: body, path: "/mcp"))
        await server.stop()
        return try Self.response(answer)
    }

    private struct UnexpectedStream: Error {}

    private static func response(_ answer: MCP.HTTPResponse) throws -> Response {
        var headers = HTTPFields()
        for (name, value) in answer.headers {
            if let name = HTTPField.Name(name) { headers[name] = value }
        }
        let status = HTTPTypes.HTTPResponse.Status(code: answer.statusCode)
        switch answer.body {
        case .empty:
            return Response(status: status, headers: headers)
        case .data(let data):
            return Response(
                status: status, headers: headers, body: ResponseBody(byteBuffer: ByteBuffer(bytes: data)))
        case .stream:
            // Only notifications make the SDK answer with a stream, and no tool sends any.
            throw UnexpectedStream()
        }
    }
}

/// What has to be known about a message before the SDK reads it. Everything wrong with it is left for
/// the SDK to answer.
struct MessageHead {
    let method: String?
    let id: JSON
    /// Whether to answer by the rules of 2026-07-28, under which a request says its protocol version
    /// itself.
    let isStateless: Bool

    init(_ body: Data, versionHeader: String?) {
        let message = try? JSON(parsing: body)
        method = message?["method"]?.stringValue
        id = message?["id"] ?? .null
        isStateless =
            message?["params"]?["_meta"]?[MetaKey.protocolVersion] != nil
            || versionHeader.map { Version.stateless.contains($0) } ?? false
    }
}
