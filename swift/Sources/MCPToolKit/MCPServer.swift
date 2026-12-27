import JSONKit
public import MCP
public import ServerSupport

/// The one place where tools meet the MCP SDK. Tool targets never need it.
extension ToolRegistry {
    /// An MCP server that answers with these tools for one request.
    ///
    /// Made for each HTTP request, so the caller's credentials live only in its handlers and go when it
    /// does. Stop it once the request is answered.
    ///
    /// - Parameters:
    ///   - protocolVersions: The MCP revisions to serve, newest first.
    ///   - willCall: Runs as each tool call starts. What it returns runs when the call ends, even if
    ///     the client has hung up.
    public func makeServer(
        name: String,
        version: String,
        instructions: String,
        protocolVersions: [String],
        context: ToolContext,
        limiter: ToolCallLimiter?,
        willCall: @escaping @Sendable () -> (@Sendable () -> Void) = { {} }
    ) async -> Server {
        var configuration = Server.Configuration()
        configuration.protocolVersions = protocolVersions
        let server = Server(
            name: name,
            version: version,
            instructions: instructions,
            // The tools only change with a deploy, and there is no stream to announce it on.
            capabilities: [.tools(listChanged: false)],
            configuration: configuration
        )
        let listed = tools.map(\.mcpTool)
        await server.setHandler(for: ListTools.self) { _, _ in ListTools.Result(tools: listed) }
        await server.setHandler(for: CallTool.self) { parameters, _ in
            let end = willCall()
            defer { end() }
            do {
                let output = try await call(
                    parameters.name,
                    arguments: JSONObject(parameters.arguments ?? [:]),
                    context: context,
                    limiter: limiter)
                return output.mcpResult
            } catch let error as UnknownTool {
                throw MCPError.invalidParams("Tool \(error.name) not found")
            }
        }
        return server
    }
}

extension ToolDefinition {
    var mcpTool: Tool {
        let listing = listing
        return Tool(
            name: name,
            description: description,
            inputSchema: Value(listing["inputSchema"] ?? .null),
            title: title,
            annotations: Tool.Annotations(
                title: annotations["title"]?.stringValue,
                readOnlyHint: annotations["readOnlyHint"]?.boolValue,
                destructiveHint: annotations["destructiveHint"]?.boolValue,
                idempotentHint: annotations["idempotentHint"]?.boolValue,
                openWorldHint: annotations["openWorldHint"]?.boolValue
            )
        )
    }
}

extension ToolOutput {
    var mcpResult: CallTool.Result {
        CallTool.Result(
            content: content.map { item in
                switch item {
                case .text(let text): .text(text, annotations: nil, meta: nil)
                case .image(let data, let mimeType):
                    .image(data, mimeType: mimeType, annotations: nil, meta: nil)
                }
            },
            structuredContent: structured.map { Value(.object($0)) },
            isError: isError
        )
    }
}

extension Value {
    init(_ json: JSON) {
        self =
            switch json {
            case .null: .null
            case .bool(let value): .bool(value)
            case .int(let value): .int(value)
            case .double(let value): .double(value)
            case .string(let value): .string(value)
            case .array(let items): .array(items.map { Value($0) })
            case .object(let object):
                .object(Dictionary(object.members.map { ($0.key, Value($0.value)) }) { _, last in last })
            }
    }
}

// Spelled `MCP.Value` here because dictionary literals give these types a `Value` of their own.
extension JSON {
    init(_ value: MCP.Value) {
        self =
            switch value {
            case .null: .null
            case .bool(let value): .bool(value)
            case .int(let value): .int(value)
            case .double(let value): .double(value)
            case .string(let value): .string(value)
            case .array(let items): .array(items.map { JSON($0) })
            case .object(let members): .object(JSONObject(members))
            }
    }
}

extension JSONObject {
    /// The SDK doesn't keep the order of keys, so they are sorted.
    init(_ members: [String: MCP.Value]) {
        self.init()
        for (key, value) in members.sorted(by: { $0.key < $1.key }) { self[key] = JSON(value) }
    }
}
