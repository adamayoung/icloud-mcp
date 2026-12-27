public import JSONKit

/// Who made a call: the auth scheme and, for OAuth, which registered client.
public enum CallerClient: Sendable, Equatable {
    case basic
    /// `id` is a short fingerprint of the sealed client id. `name` is what the client registered as,
    /// such as "Claude".
    case oauth(id: String?, name: String?)
    case unknown

    var json: JSON {
        switch self {
        case .basic: ["auth": "basic"]
        case .oauth(let id, let name):
            ["auth": "oauth", "id": id.map { JSON($0) }, "name": name.map { JSON($0) }]
        case .unknown: ["auth": "unknown"]
        }
    }
}

/// One line per committed (or failed) write, never for previews. App Service sends it to Log
/// Analytics, which looks for `"msg":"audit"`.
public struct AuditEvent: Sendable {
    public enum Outcome: String, Sendable {
        case done
        case failed
    }

    /// Strings are cut to this many UTF-16 units.
    static let maxLabel = 120

    public var tool: String
    public var outcome: Outcome
    public var client: CallerClient
    /// What the write touched, as flat labels: ids, folder names, a subject or title, counts. Never
    /// bodies, notes, addresses, tokens or the Apple ID. Lists and objects are left out of the line.
    public var target: JSONObject

    public init(tool: String, outcome: Outcome, client: CallerClient, target: JSONObject) {
        self.tool = tool
        self.outcome = outcome
        self.client = client
        self.target = target
    }

    public func write(to logger: ServerLogger) {
        var labels = JSONObject()
        for (key, value) in target.members {
            switch value {
            case .string(let text): labels[key] = .string(Self.label(text))
            case .array, .object: continue
            default: labels[key] = value
            }
        }
        logger.info(
            "audit",
            [
                "audit": "write", "tool": .string(tool), "outcome": .string(outcome.rawValue),
                "client": client.json, "target": .object(labels),
            ]
        )
    }

    private static func label(_ text: String) -> String {
        let line = text.replacing(/[\r\n\t]+/.matchingSemantics(.unicodeScalar), with: " ")
        guard line.utf16.count > maxLabel else { return line }
        var cut = ""
        var length = 0
        for scalar in line.unicodeScalars {
            length += UTF16.width(scalar)
            if length > maxLabel - 1 { break }
            cut.unicodeScalars.append(scalar)
        }
        return cut + "…"
    }
}
