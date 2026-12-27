/// An iCalendar or vCard component: `VCALENDAR`, `VEVENT`, `VCARD` and so on.
///
/// Holds every property and nested component, known or not, in the order they came, so an edit
/// changes only what it sets.
public struct ICalComponent: Sendable, Hashable {
    /// Lower-case name, e.g. `vevent`.
    public var name: String
    public var properties: [ICalProperty]
    public var components: [ICalComponent]

    public init(
        name: String, properties: [ICalProperty] = [], components: [ICalComponent] = []
    ) {
        self.name = name.lowercased()
        self.properties = properties
        self.components = components
    }

    /// Reads every top-level component in `text`. Empty text gives none.
    public static func parse(_ text: String) throws(ICalParseError) -> [ICalComponent] {
        try ICalParser.parse(text)
    }

    /// The component as text, ending with a line break.
    public func serialized() -> String { ICalSerializer.serialize(self) + "\r\n" }

    // MARK: Reading

    public func firstProperty(_ name: String) -> ICalProperty? {
        properties.first { $0.name == name }
    }

    public func properties(named name: String) -> [ICalProperty] {
        properties.filter { $0.name == name }
    }

    public func hasProperty(_ name: String) -> Bool {
        properties.contains { $0.name == name }
    }

    public func components(named name: String) -> [ICalComponent] {
        components.filter { $0.name == name }
    }

    // MARK: Editing

    public mutating func removeProperties(named name: String) {
        properties.removeAll { $0.name == name }
    }

    public mutating func removeComponents(named name: String) {
        components.removeAll { $0.name == name }
    }

    /// Gives the first property of this name new values where it stands, keeping its parameters, or
    /// adds `property` at the end if there is none.
    public mutating func updateValue(with property: ICalProperty) {
        guard let index = properties.firstIndex(where: { $0.name == property.name }) else {
            properties.append(property)
            return
        }
        properties[index].type = property.type
        properties[index].values = property.values
    }
}

/// One property of a component.
public struct ICalProperty: Sendable, Hashable {
    /// Lower-case name without its group, e.g. `dtstart`.
    public internal(set) var name: String
    /// Lower-case value type, e.g. `date-time`: from VALUE=, the value itself for a few properties,
    /// or the property's default. `unknown` for properties this format doesn't define, whose values
    /// are kept as written.
    public var type: String
    /// Parameters in order, without VALUE. A vCard property's group is the parameter `group`.
    public internal(set) var parameters: [ICalParameter] = []
    /// The values, usually one. Dates are held as `2026-12-03T09:00:00Z`; a structured value (N, ORG,
    /// ADR) with several parts is one `list`.
    public var values: [ICalValue]

    public init(name: String, type: String, values: [ICalValue]) {
        self.name = name.lowercased()
        self.type = type
        self.values = values
    }

    /// A text property such as SUMMARY.
    public init(name: String, text: String) {
        self.init(name: name, type: "text", values: [.text(text)])
    }

    /// A property from values as an iCalendar file writes them, e.g. `20261203T090000Z`. Text is
    /// taken as it is, not unescaped. Throws when ical.js would refuse a value, such as a bad RRULE.
    public init(name: String, type: String, valueTexts: [String]) throws(ICalParseError) {
        self.init(name: name, type: type, values: [])
        for text in valueTexts {
            values.append(
                type == "text"
                    ? .text(text)
                    : try ValueCodec.decode(
                        UTF16Text(text), type: type, format: .iCalendar, structured: false))
        }
    }

    /// The first value if it is text, dates included.
    public var text: String? { values.first?.text }

    /// Each value as an iCalendar file writes it, except that text is unescaped. This is what would
    /// be written back, so a malformed date shows up changed (see `ValueCodec`).
    public var valueTexts: [String] {
        values.map { value in
            if type == "text", let text = value.text { return text }
            return ValueCodec.encode(value, type: type, format: .iCalendar, structured: false)
        }
    }

    // MARK: Parameters

    /// A parameter's value, or the first of several.
    public func parameter(_ name: String) -> String? { rawParameter(name)?.first }

    /// All of a parameter's values, e.g. each TYPE of a phone number.
    public func parameterValues(_ name: String) -> [String] { rawParameter(name)?.all ?? [] }

    /// Sets a parameter where it stands, or adds it at the end.
    public mutating func setParameter(_ name: String, _ value: String) {
        let name = name.lowercased()
        // These are written in quotes even when there is one value and it doesn't need them.
        let isList = DesignSet.iCalendar.parameters[name]?.quotesEachValue ?? false
        setRawParameter(name, isList ? .list([.single(value)]) : .single(value))
    }

    public mutating func removeParameter(_ name: String) {
        parameters.removeAll { $0.name == name }
    }

    func rawParameter(_ name: String) -> ICalParameterValue? {
        parameters.first { $0.name == name }?.value
    }

    mutating func setRawParameter(_ name: String, _ value: ICalParameterValue) {
        if let index = parameters.firstIndex(where: { $0.name == name }) {
            parameters[index].value = value
        } else {
            parameters.append(ICalParameter(name: name, value: value))
        }
    }
}

public struct ICalParameter: Sendable, Hashable {
    /// Lower-case name.
    public let name: String
    public internal(set) var value: ICalParameterValue
}

/// A parameter's value: one, or several (`TYPE=HOME,VOICE`, or TYPE given more than once).
public enum ICalParameterValue: Sendable, Hashable {
    case single(String)
    case list([ICalParameterValue])

    public var all: [String] {
        switch self {
        case .single(let value): [value]
        case .list(let values): values.flatMap(\.all)
        }
    }

    public var first: String? { all.first }
}

public enum ICalValue: Sendable, Hashable {
    case text(String)
    case number(Double)
    case boolean(Bool)
    /// The parts of a structured value; a part with several values is a list of its own.
    case list([ICalValue])

    public var text: String? {
        if case .text(let text) = self { text } else { nil }
    }
}
