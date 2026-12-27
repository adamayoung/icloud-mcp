public import Foundation
public import JSONKit

/// What a tool answers with.
public struct ToolOutput: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case text(String)
        case image(Data, mimeType: String)
    }

    public var content: [Content]
    /// The same answer as data, for clients that read it.
    public var structured: JSONObject?
    public var isError: Bool

    public init(content: [Content], structured: JSONObject? = nil) {
        self.content = content
        self.structured = structured
        isError = false
    }

    /// The usual answer: an object, as text a model reads and as structured content.
    public static func json(_ object: JSONObject) -> ToolOutput {
        ToolOutput(content: [.text(object.json.prettyText)], structured: object)
    }

    /// An error the model can read and act on.
    static func error(_ message: String) -> ToolOutput {
        var output = ToolOutput(content: [.text(message)])
        output.isError = true
        return output
    }
}

/// Throw this to answer with an error in the tool's own words. The message is shown to the model as it
/// is, so it must hold no credentials and nothing iCloud or a socket sent.
public struct ToolError: Error, Sendable, Equatable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }
}
