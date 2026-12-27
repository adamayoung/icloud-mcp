public import JSONKit
import ServerSupport

/// One MCP tool: what a client is told about it, and what it does.
///
/// There are two kinds, and nothing in between. A `read` tool gets a ``ToolContext``. A `write` tool
/// gets a ``WriteContext`` and can only answer with what its `confirm` returns.
public struct ToolDefinition: Sendable {
    enum Handler: Sendable {
        case read(@Sendable (ToolArguments, ToolContext) async throws -> ToolOutput)
        case write(@Sendable (ToolArguments, WriteContext) async throws -> WriteOutcome)
    }

    public let name: String
    let title: String
    let description: String
    let parameters: [any ToolParameter]
    let annotations: JSONObject
    let handler: Handler

    var kind: CallKind {
        switch handler {
        case .read: .read
        case .write: .write
        }
    }

    /// A tool that changes nothing.
    ///
    /// - Parameter annotatesTitle: Repeats the title in the annotations, as the contacts tools do.
    public static func read(
        _ name: String,
        title: String,
        description: String,
        parameters: [any ToolParameter] = [],
        annotatesTitle: Bool = false,
        handler: @escaping @Sendable (ToolArguments, ToolContext) async throws -> ToolOutput
    ) -> ToolDefinition {
        ToolDefinition(
            name: name, title: title, description: description, parameters: parameters,
            annotations: [
                "title": annotatesTitle ? .string(title) : nil, "readOnlyHint": true,
                "destructiveHint": false, "openWorldHint": true,
            ],
            handler: .read(handler))
    }

    /// A tool that changes something, after a confirmed preview. It takes a `confirmToken` argument
    /// besides its own parameters.
    ///
    /// - Parameters:
    ///   - destructive: It removes or replaces something, such as moving mail to Trash.
    ///   - annotatesTitle: Repeats the title in the annotations, as the contacts tools do.
    public static func write(
        _ name: String,
        title: String,
        description: String,
        destructive: Bool = false,
        parameters: [any ToolParameter],
        annotatesTitle: Bool = false,
        handler: @escaping @Sendable (ToolArguments, WriteContext) async throws -> WriteOutcome
    ) -> ToolDefinition {
        ToolDefinition(
            name: name, title: title, description: description, parameters: parameters + [confirmToken],
            annotations: [
                "title": annotatesTitle ? .string(title) : nil, "readOnlyHint": false,
                "destructiveHint": .bool(destructive), "idempotentHint": false, "openWorldHint": true,
            ],
            handler: .write(handler))
    }

    static let confirmToken = Parameter.optional(
        "confirmToken", .string(min: 1, max: 2048),
        "Leave out to get a preview of exactly what will change, plus a confirmToken. Show the "
            + "preview to the user and, once they agree, call again with the same arguments and that "
            + "confirmToken to apply it. Tokens last 10 minutes and work once.")

    /// The tool as `tools/list` gives it.
    public var listing: JSONObject {
        var schema = ToolArguments.schema(for: parameters)
        if !parameters.isEmpty { schema["$schema"] = "https://json-schema.org/draft/2020-12/schema" }
        return [
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": .object(schema), "annotations": .object(annotations),
        ]
    }
}

/// The tools of one area, such as mail. Made once, with the iCloud module it uses, so tests pass a fake.
public protocol ToolModule: Sendable {
    /// Names the area in the log.
    var name: String { get }
    var tools: [ToolDefinition] { get }

    /// What to tell the model about an error the area knows better than the toolkit, or nil for the
    /// toolkit's words. Rejected credentials are reported and errors are logged either way.
    func message(for error: any Error) -> String?
}

extension ToolModule {
    public func message(for error: any Error) -> String? { nil }
}
