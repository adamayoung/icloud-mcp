public import ICloudCore
public import JSONKit

/// Any ``Parameter``, for listing parameters of different types together.
public protocol ToolParameter: Sendable {
    var name: String { get }
    /// The schema a client sees for this argument.
    var schema: JSONObject { get }
    var isRequired: Bool { get }

    /// Reads the argument out of a call. The toolkit calls this; tools use ``ToolArguments``.
    func read(from object: JSONObject, into arguments: inout ToolArgumentsReader)
}

/// One argument of a tool: its name, schema, default and Swift type, declared once.
///
/// ```swift
/// static let folder = Parameter.required("folder", .string(min: 1, max: 512), "Folder path.")
/// static let limit = Parameter.defaulted("limit", .integer(1...100), 25, "Messages per page.")
/// static let since = Parameter.optional("since", .day, "Received on or after this day.")
/// static let location = Parameter.clearable("location", .string(max: 1000), "null clears it.")
/// ```
///
/// A handler reads them with their types: `try arguments[folder]` is a `String`, `limit` an `Int`,
/// `since` a `String?` and `location` a `Change<String>`.
public struct Parameter<Value: Sendable>: ToolParameter {
    public let name: String
    public let schema: JSONObject
    public let isRequired: Bool
    /// What a call that leaves the argument out gets, and its JSON. Nil when that is an error.
    private let absent: (value: Value, json: JSON?)?
    private let type: SchemaType<Value>

    init(
        name: String,
        schema: JSONObject,
        type: SchemaType<Value>,
        absent: (value: Value, json: JSON?)?,
        description: String?
    ) {
        self.name = name
        var schema = schema
        if let description { schema["description"] = .string(description) }
        self.schema = schema
        self.type = type
        self.absent = absent
        isRequired = absent == nil
    }

    public func read(from object: JSONObject, into arguments: inout ToolArgumentsReader) {
        let given = object[name]
        if given == nil, let absent {
            arguments.set(name, absent.value, absent.json)
            return
        }
        if let parsed = arguments.report.at(name, { type.read(given, &$0) }) {
            arguments.set(name, parsed.value, parsed.json)
        }
    }
}

extension Parameter {
    /// An argument every call must have.
    public static func required(
        _ name: String, _ type: SchemaType<Value>, _ description: String? = nil
    ) -> Parameter {
        Parameter(name: name, schema: type.schema, type: type, absent: nil, description: description)
    }

    /// An argument that has a value when it is left out.
    public static func defaulted(
        _ name: String, _ type: SchemaType<Value>, _ value: Value, _ description: String? = nil
    ) -> Parameter where Value: JSONRepresentable {
        var schema = type.schema
        schema["default"] = value.json
        return Parameter(
            name: name, schema: schema, type: type, absent: (value, value.json), description: description)
    }

    /// An argument that is nil when it is left out. Giving `null` for it is an error.
    public static func optional<Item>(
        _ name: String, _ type: SchemaType<Item>, _ description: String? = nil
    ) -> Parameter where Value == Item? {
        Parameter(
            name: name, schema: type.schema, type: type.map { Optional($0) }, absent: (nil, nil),
            description: description)
    }

    /// A field to change: left out keeps it, null clears it, and a value sets it.
    public static func clearable<Item>(
        _ name: String, _ type: SchemaType<Item>, _ description: String? = nil
    ) -> Parameter where Value == Change<Item> {
        let type = SchemaType.clearable(type)
        return Parameter(
            name: name, schema: type.schema, type: type, absent: (.keep, nil), description: description)
    }
}

/// The checked arguments of a call.
public struct ToolArguments: Sendable {
    /// A tool read a parameter it doesn't list. A mistake in the tool, not in the call.
    struct NotDeclared: Error {
        let name: String
    }

    private struct Box<Value: Sendable>: Sendable {
        let value: Value
    }

    private var values: [String: any Sendable] = [:]
    /// The arguments as JSON, with defaults filled in and unknown ones left out.
    public private(set) var json = JSONObject()

    /// Throws only when the tool doesn't list `parameter`.
    public subscript<Value>(parameter: Parameter<Value>) -> Value {
        get throws {
            guard let box = values[parameter.name] as? Box<Value> else {
                throw NotDeclared(name: parameter.name)
            }
            return box.value
        }
    }

    fileprivate mutating func set<Value: Sendable>(_ name: String, _ value: Value, _ json: JSON?) {
        values[name] = Box(value: value)
        self.json[name] = json
    }

    init(reading object: JSONObject, as parameters: [any ToolParameter], _ report: inout ArgumentReport) {
        var reader = ToolArgumentsReader(arguments: self, report: report)
        for parameter in parameters { parameter.read(from: object, into: &reader) }
        self = reader.arguments
        report = reader.report
    }

    static func schema(for parameters: [any ToolParameter]) -> JSONObject {
        var properties = JSONObject()
        for parameter in parameters { properties[parameter.name] = .object(parameter.schema) }
        let required = parameters.filter(\.isRequired).map(\.name)
        return [
            "type": "object", "properties": .object(properties),
            "required": required.isEmpty ? nil : JSON(required),
        ]
    }
}

/// Collects arguments, and what is wrong with them, while a call is read.
public struct ToolArgumentsReader {
    fileprivate(set) var arguments: ToolArguments
    var report: ArgumentReport

    mutating func set<Value: Sendable>(_ name: String, _ value: Value, _ json: JSON?) {
        arguments.set(name, value, json)
    }
}
