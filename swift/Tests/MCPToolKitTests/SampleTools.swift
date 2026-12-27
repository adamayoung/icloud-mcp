import ICloudCore
import JSONKit
import MCPToolKit

/// A small area that shows how tools are written. It keeps one note instead of using iCloud.
struct SampleTools: ToolModule {
    let store: NoteStore
    let name = "sample"

    enum Args {
        static let query = Parameter.required("query", .string(min: 1, max: 5), "What to look for.")
        static let limit = Parameter.defaulted("limit", .integer(1...50), 20, "How many.")
        static let since = Parameter.optional("since", .day, "From this day.")
        static let people = Parameter.optional("people", .array(of: .email(max: 254), min: 1, max: 2))
        static let mode = Parameter.optional("mode", .choice(of: Mode.self))
        static let entries = Parameter.optional("entries", .array(of: .object([label, value]), max: 3))
        static let label = Parameter.optional("label", .string(max: 10))
        static let value = Parameter.required("value", .string(trimmed: true))

        static let text = Parameter.clearable("text", .string(max: 10), "New text; null clears it.")
        static let loud = Parameter.defaulted("loud", .boolean, false)
    }

    enum Mode: String, CaseIterable, Sendable { case fast, slow }

    var tools: [ToolDefinition] {
        [
            .read(
                "sample_search", title: "Search", description: "Looks.",
                parameters: [
                    Args.query, Args.limit, Args.since, Args.people, Args.mode, Args.entries,
                ]
            ) { arguments, _ in
                .json([
                    "query": JSON(try arguments[Args.query]),
                    "limit": JSON(try arguments[Args.limit]),
                    "since": JSON(try arguments[Args.since]),
                    "mode": JSON(try arguments[Args.mode]?.rawValue),
                    "entries": .array(
                        try (try arguments[Args.entries] ?? []).map { entry in
                            ["label": JSON(try entry[Args.label]), "value": JSON(try entry[Args.value])]
                        }),
                ])
            },
            .read("sample_fail", title: "Fail", description: "Fails.") { _, _ in
                throw store.failure ?? ToolError("Nothing to fail with.")
            },
            .read("sample_undeclared", title: "Undeclared", description: "Has a mistake.") { arguments, _ in
                .json(["query": JSON(try arguments[Args.query])])
            },
            .write(
                "sample_edit", title: "Edit", description: "Edits.", destructive: true,
                parameters: [Args.text, Args.loud]
            ) { arguments, context in
                let change = try arguments[Args.text]
                return try await context.confirm(
                    plan: {
                        if change.isKeep { throw ToolError("Nothing to change.") }
                        return change.applied(to: store.text)
                    },
                    preview: { ["from": JSON(store.text), "to": JSON($0)] },
                    commit: { text in
                        try store.set(text)
                        return ["text": JSON(text)]
                    },
                    audit: { text, result in ["text": JSON(text), "worked": .bool(result != nil)] })
            },
        ]
    }

    func message(for error: any Error) -> String? {
        (error as? ICloudError) == .unavailable(.init(status: 418)) ? "Short and stout." : nil
    }
}
