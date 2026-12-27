import Foundation
import TestSupport
import Testing

@testable import ContentLineKit

/// Holds the parser and serialiser to what ical.js made of the same documents. `Tests/Fixtures/ContentLineKit/generate.mjs`
/// writes the expectations.
@Suite struct ICalJSParityTests {
    struct Row: Decodable {
        let input: String
        let error: Bool?
        let tree: Tree?
        let text: String?
    }

    struct Tree: Decodable, Equatable {
        struct Property: Decodable, Equatable {
            let name: String
            let parameters: [[JSON]]
            let type: String
            let values: [JSON]
        }

        let name: String
        let properties: [Property]
        let components: [Tree]

        init(_ component: ICalComponent) {
            name = component.name
            properties = component.properties.map { property in
                Property(
                    name: property.name,
                    parameters: property.parameters.map { [.string($0.name), JSON($0.value)] },
                    type: property.type,
                    values: property.values.map(JSON.init))
            }
            components = component.components.map(Tree.init)
        }
    }

    enum JSON: Decodable, Equatable {
        case string(String), number(Double), boolean(Bool), array([JSON])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Bool.self) {
                self = .boolean(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else {
                self = .array(try container.decode([JSON].self))
            }
        }

        init(_ value: ICalValue) {
            switch value {
            case .text(let text): self = .string(text)
            case .number(let number): self = .number(number)
            case .boolean(let flag): self = .boolean(flag)
            case .list(let values): self = .array(values.map(JSON.init))
            }
        }

        init(_ value: ICalParameterValue) {
            switch value {
            case .single(let text): self = .string(text)
            case .list(let values): self = .array(values.map(JSON.init))
            }
        }

        // String's own `==` treats composed and decomposed accents as equal, which would hide a change.
        static func == (left: JSON, right: JSON) -> Bool {
            switch (left, right) {
            case (.string(let a), .string(let b)): Array(a.utf8) == Array(b.utf8)
            case (.number(let a), .number(let b)): a == b
            case (.boolean(let a), .boolean(let b)): a == b
            case (.array(let a), .array(let b)): a == b
            default: false
            }
        }
    }

    static func rows() throws -> [Row] {
        let file = RepoPaths.package.appending(
            path: "Tests/Fixtures/ContentLineKit/documents.jsonl")
        return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"))
            .map { try JSONDecoder().decode(Row.self, from: $0) }
    }

    @Test func readsAndWritesWhatICalJSDoes() throws {
        let rows = try Self.rows()
        #expect(rows.count == 300)
        for row in rows {
            guard row.error != true else {
                #expect(throws: ICalParseError.self, "\(row.input)") { try ICalComponent.parse(row.input) }
                continue
            }
            let parsed = try ICalComponent.parse(row.input)
            #expect(parsed.map(Tree.init) == [try #require(row.tree)], "\(row.input)")
            let written = parsed.map { $0.serialized() }.joined()
            #expect(Array(written.utf8) == Array((row.text ?? "").utf8), "\(row.input)")
        }
    }
}
