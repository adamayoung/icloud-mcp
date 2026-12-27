import Foundation

/// A JSON value that keeps the order of its keys and writes itself as JavaScript's
/// `JSON.stringify` does, so a response is the same bytes the TypeScript server sends.
enum JSONText: Equatable {
    case null
    case bool(Bool)
    case number(Int)
    case string(String)
    case array([JSONText])
    case object([(key: String, value: JSONText)])

    /// An object without the members whose value is nil, as `JSON.stringify` drops `undefined`.
    static func object(dropping members: KeyValuePairs<String, JSONText?>) -> JSONText {
        .object(members.compactMap { member in member.value.map { (key: member.key, value: $0) } })
    }

    static func strings(_ values: [String]) -> JSONText { .array(values.map { .string($0) }) }

    /// `JSON.stringify(value)`.
    var compact: String {
        var out = ""
        write(to: &out, indent: nil, depth: 0)
        return out
    }

    /// `JSON.stringify(value, null, 2)`.
    var pretty: String {
        var out = ""
        write(to: &out, indent: 2, depth: 0)
        return out
    }

    private func write(to out: inout String, indent: Int?, depth: Int) {
        func line(_ depth: Int) {
            guard let indent else { return }
            out += "\n" + String(repeating: " ", count: indent * depth)
        }
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .number(let value): out += String(value)
        case .string(let value): Self.quote(value, into: &out)
        case .array(let items):
            if items.isEmpty {
                out += "[]"
                return
            }
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                line(depth + 1)
                item.write(to: &out, indent: indent, depth: depth + 1)
            }
            line(depth)
            out += "]"
        case .object(let members):
            if members.isEmpty {
                out += "{}"
                return
            }
            out += "{"
            for (index, member) in members.enumerated() {
                if index > 0 { out += "," }
                line(depth + 1)
                Self.quote(member.key, into: &out)
                out += indent == nil ? ":" : ": "
                member.value.write(to: &out, indent: indent, depth: depth + 1)
            }
            line(depth)
            out += "}"
        }
    }

    private static func quote(_ text: String, into out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    static func == (lhs: JSONText, rhs: JSONText) -> Bool { lhs.compact == rhs.compact }
}

/// A parsed JSON value, for reading a request body. Only what registration looks at.
enum JSONInput: Decodable {
    case null
    case bool(Bool)
    case number
    case string(String)
    case array([JSONInput])
    case object([String: JSONInput])

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let string = try? value.decode(String.self) {
            self = .string(string)
        } else if (try? value.decode(Double.self)) != nil {
            self = .number
        } else if let array = try? value.decode([JSONInput].self) {
            self = .array(array)
        } else {
            self = .object(try value.decode([String: JSONInput].self))
        }
    }

    /// The name zod gives this kind of value in "expected string, received number".
    var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}
