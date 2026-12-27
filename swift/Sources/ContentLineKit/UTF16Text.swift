/// Text addressed by UTF-16 position.
///
/// ical.js slices values by position (`20261203` is characters 0-4, 4-6 and 6-8) and works out where
/// a value starts by adding up lengths. Matching it on odd input needs the same units, and Swift's
/// `Character` would also join a delimiter to a combining mark that follows it.
struct UTF16Text: Sendable, Hashable, ExpressibleByStringLiteral {
    var units: ArraySlice<UInt16>

    init(units: ArraySlice<UInt16>) { self.units = units }
    init(_ string: String) { units = Array(string.utf16)[...] }
    init(stringLiteral value: String) { self.init(value) }

    var string: String { String(decoding: units, as: UTF16.self) }
    var count: Int { units.count }
    var isEmpty: Bool { units.isEmpty }

    /// The unit at `offset`, or `nil` outside the text.
    subscript(offset: Int) -> UInt16? {
        offset >= 0 && offset < units.count ? units[units.startIndex + offset] : nil
    }

    /// Like JavaScript's `slice` with non-negative bounds: out of range is cut short, not an error.
    func slice(_ from: Int, _ to: Int = .max) -> UTF16Text {
        let low = min(max(from, 0), count)
        let high = max(low, min(to, count))
        return UTF16Text(units: units[(units.startIndex + low)..<(units.startIndex + high)])
    }

    func firstIndex(of unit: Unicode.Scalar, from: Int = 0) -> Int? {
        let start = units.startIndex + min(max(from, 0), count)
        let code = UInt16(truncatingIfNeeded: unit.value)
        return units[start...].firstIndex(of: code).map { $0 - units.startIndex }
    }

    func contains(_ unit: Unicode.Scalar) -> Bool { firstIndex(of: unit) != nil }

    /// Where `delimiter` next appears without a backslash right before it.
    func firstUnescapedIndex(of delimiter: UTF16Text, from: Int) -> Int? {
        guard let first = delimiter.units.first, count >= delimiter.count else { return nil }
        var position = from
        while position <= count - delimiter.count {
            let here = units.startIndex + position
            if units[here] == first, units[here..<(here + delimiter.count)] == delimiter.units,
                position == 0 || units[here - 1] != 0x5C
            {
                return position
            }
            position += 1
        }
        return nil
    }

    /// The text without the white space JavaScript's `trim` removes at either end.
    var trimmed: UTF16Text {
        let isSpace = { (unit: UInt16) in
            Unicode.Scalar(unit)?.isJavaScriptWhitespace ?? false
        }
        guard let first = units.firstIndex(where: { !isSpace($0) }),
            let last = units.lastIndex(where: { !isSpace($0) })
        else { return UTF16Text(units: []) }
        return UTF16Text(units: units[first...last])
    }

    static func + (left: UTF16Text, right: UTF16Text) -> UTF16Text {
        UTF16Text(units: left.units + right.units)
    }

    static func == (text: UInt16?, scalar: UTF16Text) -> Bool {
        scalar.count == 1 && text == scalar.units.first
    }
}

extension Unicode.Scalar {
    /// White space as JavaScript's `trim` and `\s` see it.
    public var isJavaScriptWhitespace: Bool {
        switch value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F,
            0x3000, 0xFEFF:
            true
        default: false
        }
    }
}

/// Numbers read and written as JavaScript does, so they come back as ical.js would write them.
enum JavaScriptNumber {
    /// `parseInt(text, 10)`: a leading integer, ignoring whatever follows it.
    static func parseInt(_ text: String) -> Double? {
        leadingNumber(in: text, allowsFraction: false)
    }

    /// `parseFloat(text)`.
    static func parseFloat(_ text: String) -> Double? {
        leadingNumber(in: text, allowsFraction: true)
    }

    private static func leadingNumber(in text: String, allowsFraction: Bool) -> Double? {
        let bytes = Array(text.unicodeScalars.drop(while: \.isJavaScriptWhitespace))
        var end = 0
        func digits() -> Int {
            let start = end
            while end < bytes.count, ("0"..."9").contains(bytes[end]) { end += 1 }
            return end - start
        }
        if let sign = bytes.first, sign == "+" || sign == "-" { end = 1 }
        var found = digits()
        if allowsFraction {
            if end < bytes.count, bytes[end] == "." {
                let point = end
                end += 1
                let fraction = digits()
                found += fraction
                if fraction == 0 { end = point }
            }
            if found > 0, end < bytes.count, bytes[end] == "e" || bytes[end] == "E" {
                let mantissa = end
                end += 1
                if end < bytes.count, bytes[end] == "+" || bytes[end] == "-" { end += 1 }
                if digits() == 0 { end = mantissa }
            }
        }
        guard found > 0 else { return nil }
        var number = String.UnicodeScalarView()
        number.append(contentsOf: bytes[..<end])
        return Double(String(number))
    }

    /// `String(number)`.
    static func format(_ number: Double) -> String {
        if number == 0 { return "0" }
        guard number.isFinite else {
            return number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity"
        }
        // Swift and JavaScript pick the same shortest digits and lay them out differently.
        let parts = "\(number.magnitude)".split(separator: "e")
        let mantissa = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        let whole = String(mantissa[0])
        let fraction = mantissa.count > 1 && mantissa[1] != "0" ? String(mantissa[1]) : ""
        let exponent = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let all = whole + fraction
        let leadingZeros = all.prefix { $0 == "0" }.count
        var digits = String(all.dropFirst(leadingZeros))
        while digits.hasSuffix("0") { digits.removeLast() }
        /// Where the decimal point falls, counted from the start of `digits`.
        let point = whole.count + exponent - leadingZeros

        let text: String
        if digits.count <= point, point <= 21 {
            text = digits + String(repeating: "0", count: point - digits.count)
        } else if point > 0, point <= 21 {
            text = "\(digits.prefix(point)).\(digits.dropFirst(point))"
        } else if point > -6, point <= 0 {
            text = "0." + String(repeating: "0", count: -point) + digits
        } else {
            let power = point - 1
            let rest = digits.dropFirst()
            text =
                "\(digits.prefix(1))\(rest.isEmpty ? "" : ".\(rest)")e\(power < 0 ? "-" : "+")\(power.magnitude)"
        }
        return number < 0 ? "-\(text)" : text
    }
}
