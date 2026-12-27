/// A JSON value. Objects keep the order their keys were written in, so tool results read in the
/// order a person would put them, and compare without regard to it, as JSON does.
public enum JSON: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object(JSONObject)

    /// Any value with a JSON form. An optional that is nil becomes `null`.
    ///
    /// To leave a key out instead, give a nil `JSON?`: `["note": note.map { JSON($0) }]`.
    public init(_ value: some JSONRepresentable) {
        self = value.json
    }

    public var isNull: Bool { self == .null }

    public var stringValue: String? {
        if case .string(let value) = self { value } else { nil }
    }

    /// A whole number, however it was spelled: JSON does not tell `5` from `5.0`.
    public var intValue: Int? {
        switch self {
        case .int(let value): value
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    public var arrayValue: [JSON]? {
        if case .array(let value) = self { value } else { nil }
    }

    public var objectValue: JSONObject? {
        if case .object(let value) = self { value } else { nil }
    }

    /// The value of `key`, or nil when this is not an object or has no such key.
    public subscript(key: String) -> JSON? { objectValue?[key] }

    /// The item at `index`, or nil when this is not an array or is shorter.
    public subscript(index: Int) -> JSON? {
        guard let items = arrayValue, items.indices.contains(index) else { return nil }
        return items[index]
    }

    public static func == (a: JSON, b: JSON) -> Bool {
        switch (a, b) {
        case (.null, .null): true
        case (.bool(let a), .bool(let b)): a == b
        case (.int(let a), .int(let b)): a == b
        case (.int(let a), .double(let b)), (.double(let b), .int(let a)): Int(exactly: b) == a
        case (.double(let a), .double(let b)): a == b
        case (.string(let a), .string(let b)): a.utf8.elementsEqual(b.utf8)
        case (.array(let a), .array(let b)): a == b
        case (.object(let a), .object(let b)): a == b
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .bool(let value): hasher.combine(value)
        case .int(let value): hasher.combine(value)
        case .double(let value):
            if let whole = Int(exactly: value) { hasher.combine(whole) } else { hasher.combine(value) }
        case .string(let value): hasher.combine(value)
        case .array(let value): hasher.combine(value)
        case .object(let value): hasher.combine(value)
        }
    }
}

/// The members of a JSON object, in the order they were added.
///
/// In a literal, a nil value leaves its key out, as `undefined` does in JavaScript, and `.null` is
/// JSON's null.
public struct JSONObject: Sendable, Hashable {
    /// Keys are compared by their code points, as JSON does, not by canonical equivalence.
    private struct Name: Sendable, Hashable {
        let utf8: [UInt8]
        init(_ key: String) { utf8 = Array(key.utf8) }
    }

    public private(set) var members: [(key: String, value: JSON)] = []
    private var positions: [Name: Int] = [:]

    public init() {}

    public var isEmpty: Bool { members.isEmpty }
    public var count: Int { members.count }
    public var keys: [String] { members.map(\.key) }

    /// Setting a key that exists replaces its value in place. Setting nil removes the key.
    public subscript(key: String) -> JSON? {
        get { positions[Name(key)].map { members[$0].value } }
        set {
            let id = Name(key)
            switch (positions[id], newValue) {
            case (let position?, let value?):
                members[position].value = value
            case (nil, let value?):
                positions[id] = members.count
                members.append((key, value))
            case (let position?, nil):
                members.remove(at: position)
                positions = [:]
                for (index, member) in members.enumerated() { positions[Name(member.key)] = index }
            case (nil, nil):
                break
            }
        }
    }

    /// This object with `other`'s members added or replaced.
    public func merging(_ other: JSONObject) -> JSONObject {
        var merged = self
        for (key, value) in other.members { merged[key] = value }
        return merged
    }

    public static func == (a: JSONObject, b: JSONObject) -> Bool {
        a.count == b.count && a.members.allSatisfy { b[$0.key] == $0.value }
    }

    public func hash(into hasher: inout Hasher) {
        // The same whatever the order.
        var combined = 0
        for (key, value) in members {
            var member = Hasher()
            member.combine(Name(key))
            member.combine(value)
            combined ^= member.finalize()
        }
        hasher.combine(combined)
    }
}

// MARK: Literals

extension JSONObject: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSON?)...) {
        for (key, value) in elements { self[key] = value }
    }
}

extension JSON: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSON?)...) {
        var object = JSONObject()
        for (key, value) in elements { object[key] = value }
        self = .object(object)
    }
}

extension JSON: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
}

extension JSON: ExpressibleByStringInterpolation {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSON: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSON: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSON: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}
