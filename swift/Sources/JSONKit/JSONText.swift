/// JSON as text, byte for byte what JavaScript's `JSON.stringify` writes. Confirm tokens hash
/// `canonicalText`, so its output must never change.
extension JSON {
    /// `JSON.stringify(value)`.
    public var text: String {
        var writer = JSONWriter(indent: nil, sorted: false)
        writer.write(self)
        return writer.output
    }

    /// `JSON.stringify(value, null, 2)`.
    public var prettyText: String {
        var writer = JSONWriter(indent: 2, sorted: false)
        writer.write(self)
        return writer.output
    }

    /// Compact, with the keys of every object sorted by UTF-16 code unit, so equal values give equal text.
    public var canonicalText: String {
        var writer = JSONWriter(indent: nil, sorted: true)
        writer.write(self)
        return writer.output
    }
}

private struct JSONWriter {
    let indent: Int?
    let sorted: Bool
    var output = ""
    private var depth = 0

    init(indent: Int?, sorted: Bool) {
        self.indent = indent
        self.sorted = sorted
    }

    mutating func write(_ value: JSON) {
        switch value {
        case .null: output += "null"
        case .bool(let value): output += value ? "true" : "false"
        case .int(let value): output += String(value)
        case .double(let value): output += Self.number(value)
        case .string(let value): write(string: value)
        case .array(let items):
            list("[", "]", items) { writer, item in writer.write(item) }
        case .object(let object):
            var members = object.members
            if sorted { members.sort { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) } }
            list("{", "}", members) { writer, member in
                writer.write(string: member.key)
                writer.output += writer.indent == nil ? ":" : ": "
                writer.write(member.value)
            }
        }
    }

    private mutating func list<Item>(
        _ open: String, _ close: String, _ items: [Item], _ writeItem: (inout JSONWriter, Item) -> Void
    ) {
        output += open
        guard !items.isEmpty else {
            output += close
            return
        }
        depth += 1
        for (index, item) in items.enumerated() {
            if index > 0 { output += "," }
            newLine()
            writeItem(&self, item)
        }
        depth -= 1
        newLine()
        output += close
    }

    private mutating func newLine() {
        guard let indent else { return }
        output += "\n" + String(repeating: " ", count: indent * depth)
    }

    private mutating func write(string: String) {
        output += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\u{8}": output += "\\b"
            case "\t": output += "\\t"
            case "\n": output += "\\n"
            case "\u{c}": output += "\\f"
            case "\r": output += "\\r"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }

    /// JavaScript's `Number` to text: the shortest digits that read back the same, plain between
    /// 1e-6 and 1e21 and with an exponent outside.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        guard value != 0 else { return "0" }
        // Swift finds the same shortest digits and only lays them out differently.
        let text = String(value.magnitude.description)
        let parts = text.split(separator: "e", maxSplits: 1)
        let mantissa = parts[0].split(separator: ".", maxSplits: 1)
        let whole = String(mantissa[0])
        let fraction = mantissa.count > 1 ? String(mantissa[1]) : ""
        let exponent = parts.count > 1 ? Int(parts[1]) ?? 0 : 0

        let allDigits = whole + fraction
        let leadingZeros = allDigits.prefix { $0 == "0" }.count
        var digits = String(allDigits.dropFirst(leadingZeros))
        while digits.count > 1, digits.hasSuffix("0") { digits.removeLast() }
        // The value is 0.<digits> times ten to the `point`.
        let point = whole.count + exponent - leadingZeros

        let sign = value < 0 ? "-" : ""
        if point > 21 || point < -5 {
            let rest = digits.dropFirst()
            let power = point - 1
            return sign + digits.prefix(1) + (rest.isEmpty ? "" : "." + rest)
                + "e" + (power < 0 ? "-" : "+") + String(power.magnitude)
        }
        if point <= 0 { return sign + "0." + String(repeating: "0", count: -point) + digits }
        if point >= digits.count {
            return sign + digits + String(repeating: "0", count: point - digits.count)
        }
        return sign + digits.prefix(point) + "." + digits.dropFirst(point)
    }
}
