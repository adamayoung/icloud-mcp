import ICloudCore
public import JSONKit

/// One JSON type an argument can have: the schema a client sees, and the check that enforces it.
///
/// The MCP SDK does not check arguments, so this does. The messages are the ones zod gives, which are
/// what models calling the TypeScript server read.
public struct SchemaType<Value: Sendable>: Sendable {
    /// The JSON Schema keywords, such as `type` and `maxLength`.
    var schema: JSONObject
    /// Reads a value, or reports why not and returns nil. A value that is readable but breaks a limit
    /// is reported and still returned, so a caller hears about every problem at once.
    var read: @Sendable (JSON?, inout ArgumentReport) -> Parsed<Value>?

    init(schema: JSONObject, read: @escaping @Sendable (JSON?, inout ArgumentReport) -> Parsed<Value>?) {
        self.schema = schema
        self.read = read
    }

    /// Adds a description to the type itself, for a type inside a list or one that can be null.
    public func described(_ text: String) -> SchemaType {
        var copy = self
        copy.schema["description"] = .string(text)
        return copy
    }

    /// Adds a rule the schema can't express. `message` is what the model reads when it is broken.
    public func refined(_ message: String, _ isValid: @escaping @Sendable (Value) -> Bool) -> SchemaType {
        SchemaType(schema: schema) { [read] json, report in
            guard let parsed = read(json, &report) else { return nil }
            if !isValid(parsed.value) { report.add(message) }
            return parsed
        }
    }

    /// Reads the checked value as another type, such as one from an iCloud module.
    public func map<Other: Sendable>(_ transform: @escaping @Sendable (Value) -> Other) -> SchemaType<Other> {
        SchemaType<Other>(schema: schema) { [read] json, report in
            read(json, &report).map { Parsed(value: transform($0.value), json: $0.json) }
        }
    }
}

/// A checked value, and its JSON with defaults filled in, which is what confirm tokens are bound to.
struct Parsed<Value: Sendable>: Sendable {
    var value: Value
    var json: JSON
}

/// What is wrong with the arguments of a call.
struct ArgumentReport {
    private(set) var problems: [String] = []
    private var path: [String] = []

    mutating func add(_ message: String) {
        problems.append(path.isEmpty ? message : "\(path.joined(separator: ".")): \(message)")
    }

    mutating func expected(_ type: String, got json: JSON?) {
        add("Invalid input: expected \(type), received \(Self.typeName(json))")
    }

    mutating func at<Result>(_ step: String, _ work: (inout ArgumentReport) -> Result) -> Result {
        path.append(step)
        defer { path.removeLast() }
        return work(&self)
    }

    private static func typeName(_ json: JSON?) -> String {
        switch json {
        case nil: "undefined"
        case .null: "null"
        case .bool: "boolean"
        case .int, .double: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}

// MARK: Strings

extension SchemaType where Value == String {
    /// - Parameters:
    ///   - min: Fewest characters, counted in UTF-16 units as JavaScript and JSON Schema clients do.
    ///   - max: Most characters.
    ///   - trimmed: Removes white space around the text before checking it.
    ///   - pattern: A regular expression the whole text must match, shown to the client as written.
    ///   - format: The JSON Schema `format` keyword. Shown only: check it with `pattern` or `refined`.
    ///   - message: What to say when `pattern` doesn't match.
    public static func string(
        min: Int? = nil,
        max: Int? = nil,
        trimmed: Bool = false,
        pattern: String? = nil,
        format: String? = nil,
        message: String? = nil
    ) -> SchemaType {
        if let pattern {
            precondition(Pattern(pattern) != nil, "Invalid pattern in a tool's schema: \(pattern)")
        }
        return SchemaType(
            schema: [
                "type": "string", "minLength": min.map { JSON($0) }, "maxLength": max.map { JSON($0) },
                "format": format.map { JSON($0) }, "pattern": pattern.map { JSON($0) },
            ]
        ) { json, report in
            guard case .string(var text) = json else {
                report.expected("string", got: json)
                return nil
            }
            if trimmed { text = text.trimmingJavaScriptWhitespace() }
            let length = text.utf16.count
            if let min, length < min { report.add("Too small: expected string to have >=\(min) characters") }
            if let max, length > max {
                report.add("Too big: expected string to have <=\(max) characters")
                // Don't run a pattern over text of any size.
                return Parsed(value: text, json: .string(text))
            }
            if let pattern, Pattern(pattern)?.matches(text) != true {
                report.add(message ?? "Invalid string: must match pattern /\(pattern)/")
            }
            return Parsed(value: text, json: .string(text))
        }
    }

    /// An email address.
    public static func email(max: Int) -> SchemaType {
        .string(
            max: max,
            pattern:
                #"^(?:[A-Za-z0-9_'+\-]+\.)*[A-Za-z0-9_'+\-]*[A-Za-z0-9_+-]@(?:[A-Za-z0-9][A-Za-z0-9\-]*\.)+[A-Za-z]{2,}$"#,
            format: "email",
            message: "Invalid email address"
        )
    }

    /// A day that exists, as `YYYY-MM-DD`.
    public static var day: SchemaType {
        .string(
            pattern:
                #"^(?:(?:\d\d[2468][048]|\d\d[13579][26]|\d\d0[48]|[02468][048]00|[13579][26]00)-02-29|\d{4}-(?:(?:0[13578]|1[02])-(?:0[1-9]|[12]\d|3[01])|(?:0[469]|11)-(?:0[1-9]|[12]\d|30)|(?:02)-(?:0[1-9]|1\d|2[0-8])))$"#,
            format: "date",
            message: "Invalid ISO date"
        )
    }
}

/// A JavaScript regular expression that must match all of a text.
private struct Pattern {
    let regex: Regex<AnyRegexOutput>

    init?(_ source: String) {
        // Code points, as JavaScript compares them, so "\r\n" is two characters and not one.
        guard let regex = try? Regex(source) else { return nil }
        self.regex = regex.matchingSemantics(.unicodeScalar).asciiOnlyDigits().asciiOnlyWordCharacters()
    }

    func matches(_ text: String) -> Bool { (try? regex.wholeMatch(in: text)) != nil }
}

extension String {
    /// What JavaScript's `trim()` removes.
    func trimmingJavaScriptWhitespace() -> String {
        func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar {
            case "\t", "\n", "\u{b}", "\u{c}", "\r", "\u{2028}", "\u{2029}", "\u{feff}": true
            default: scalar.properties.generalCategory == .spaceSeparator
            }
        }
        var rest = unicodeScalars[...]
        while let first = rest.first, isSpace(first) { rest.removeFirst() }
        while let last = rest.last, isSpace(last) { rest.removeLast() }
        return String(rest)
    }
}

// MARK: Numbers, booleans and choices

/// The largest whole number JavaScript holds exactly.
private let maxSafeInteger = 9_007_199_254_740_991

extension SchemaType where Value == Int {
    public static func integer(_ range: ClosedRange<Int>) -> SchemaType {
        integer(
            schema: ["type": "integer", "minimum": JSON(range.lowerBound), "maximum": JSON(range.upperBound)]
        ) { value, report in
            if value < range.lowerBound {
                report.add("Too small: expected number to be >=\(range.lowerBound)")
            }
            if value > range.upperBound { report.add("Too big: expected number to be <=\(range.upperBound)") }
        }
    }

    public static func integer(_ range: PartialRangeFrom<Int>) -> SchemaType {
        integer(range.lowerBound...maxSafeInteger)
    }

    /// A whole number above zero, such as a message UID.
    public static var positiveInteger: SchemaType {
        integer(
            schema: ["type": "integer", "exclusiveMinimum": 0, "maximum": JSON(maxSafeInteger)]
        ) { value, report in
            if value <= 0 { report.add("Too small: expected number to be >0") }
            if value > maxSafeInteger { report.add("Too big: expected int to be <=\(maxSafeInteger)") }
        }
    }

    private static func integer(
        schema: JSONObject,
        check: @escaping @Sendable (Int, inout ArgumentReport) -> Void
    ) -> SchemaType {
        SchemaType(schema: schema) { json, report in
            guard let number = json?.doubleValue else {
                report.expected("number", got: json)
                return nil
            }
            guard let value = json?.intValue else {
                // Whole, but outside Int: too big either way.
                if number.rounded() == number {
                    report.add("Too big: expected int to be <=\(maxSafeInteger)")
                } else {
                    report.expected("int", got: json)
                }
                return nil
            }
            check(value, &report)
            return Parsed(value: value, json: .int(value))
        }
    }
}

extension SchemaType where Value == Bool {
    public static var boolean: SchemaType {
        SchemaType(schema: ["type": "boolean"]) { json, report in
            guard case .bool(let value) = json else {
                report.expected("boolean", got: json)
                return nil
            }
            return Parsed(value: value, json: .bool(value))
        }
    }
}

extension SchemaType where Value: RawRepresentable & CaseIterable, Value.RawValue == String {
    /// One of an enum's raw values.
    public static func choice(of type: Value.Type = Value.self) -> SchemaType {
        let names = type.allCases.map(\.rawValue)
        return SchemaType(schema: ["type": "string", "enum": JSON(names)]) { json, report in
            guard let name = json?.stringValue, let value = Value(rawValue: name) else {
                report.add(
                    "Invalid option: expected one of \(names.map { "\"\($0)\"" }.joined(separator: "|"))")
                return nil
            }
            return Parsed(value: value, json: .string(name))
        }
    }
}

// MARK: Lists, objects and null

extension SchemaType {
    /// A list whose items are all of one type.
    public static func array<Item: Sendable>(
        of item: SchemaType<Item>,
        min: Int? = nil,
        max: Int? = nil
    ) -> SchemaType where Value == [Item] {
        SchemaType(
            schema: [
                "type": "array", "items": .object(item.schema), "minItems": min.map { JSON($0) },
                "maxItems": max.map { JSON($0) },
            ]
        ) { json, report in
            guard case .array(let items) = json else {
                report.expected("array", got: json)
                return nil
            }
            if let min, items.count < min { report.add("Too small: expected array to have >=\(min) items") }
            if let max, items.count > max {
                report.add("Too big: expected array to have <=\(max) items")
                return nil
            }
            var parsed: [Parsed<Item>] = []
            for (index, element) in items.enumerated() {
                if let value = report.at("\(index)", { item.read(element, &$0) }) { parsed.append(value) }
            }
            return Parsed(value: parsed.map(\.value), json: .array(parsed.map(\.json)))
        }
    }

    /// An object with fields of its own, read as arguments are.
    public static func object(_ fields: [any ToolParameter]) -> SchemaType where Value == ToolArguments {
        SchemaType(schema: ToolArguments.schema(for: fields)) { json, report in
            guard case .object(let object) = json else {
                report.expected("object", got: json)
                return nil
            }
            let arguments = ToolArguments(reading: object, as: fields, &report)
            return Parsed(value: arguments, json: .object(arguments.json))
        }
    }

    /// The type, or null to clear the field.
    static func clearable<Item>(_ item: SchemaType<Item>) -> SchemaType where Value == Change<Item> {
        SchemaType(schema: ["anyOf": [.object(item.schema), ["type": "null"]]]) { json, report in
            if json == .null { return Parsed(value: .clear, json: .null) }
            return item.read(json, &report).map { Parsed(value: .set($0.value), json: $0.json) }
        }
    }
}
