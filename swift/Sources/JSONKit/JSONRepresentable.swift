/// A value with a JSON form, for `JSON(_:)`.
public protocol JSONRepresentable {
    var json: JSON { get }
}

extension JSON: JSONRepresentable {
    public var json: JSON { self }
}

extension JSONObject: JSONRepresentable {
    public var json: JSON { .object(self) }
}

extension String: JSONRepresentable {
    public var json: JSON { .string(self) }
}

extension Bool: JSONRepresentable {
    public var json: JSON { .bool(self) }
}

extension Int: JSONRepresentable {
    public var json: JSON { .int(self) }
}

extension UInt32: JSONRepresentable {
    public var json: JSON { .int(Int(self)) }
}

extension Double: JSONRepresentable {
    public var json: JSON { .double(self) }
}

extension Array: JSONRepresentable where Element: JSONRepresentable {
    public var json: JSON { .array(map(\.json)) }
}

extension Optional: JSONRepresentable where Wrapped: JSONRepresentable {
    public var json: JSON { self?.json ?? .null }
}

/// String enums only have to say they conform.
extension JSONRepresentable where Self: RawRepresentable, RawValue == String {
    public var json: JSON { .string(rawValue) }
}
