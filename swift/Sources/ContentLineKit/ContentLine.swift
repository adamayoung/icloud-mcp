/// The text layer shared by iCalendar and vCard: folded lines, and what a line says before anyone
/// interprets its value.
///
/// Contact edits work directly on these lines, so every property they don't touch goes back to
/// iCloud exactly as it was stored. Calendar edits work on `ICalComponent` instead.
public struct ContentLine: Sendable, Hashable {
    /// The unfolded line, exactly as stored or as generated.
    public let raw: String
    /// Apple's `itemN` grouping, lower-cased, or `nil`.
    public let group: String?
    /// Upper-case property name, or empty when the line has none.
    public let name: String

    /// Reads the name and group from an unfolded line. A line that isn't a property is kept with an
    /// empty name, so it can still be written back.
    public init(raw: String) {
        self.raw = raw
        let head = raw.utf8.prefix { $0 != UInt8(ascii: ";") && $0 != UInt8(ascii: ":") }
        let parts = head.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard head.count < raw.utf8.count, (1...2).contains(parts.count),
            parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isNameByte) })
        else {
            group = nil
            name = ""
            return
        }
        group = parts.count == 2 ? String(Substring(parts[0])).lowercased() : nil
        name = String(Substring(parts[parts.count - 1])).uppercased()
    }

    /// Builds a line from its parts. `parameters` are written as given (`type=HOME`), and `value`
    /// must already be escaped.
    public init(name: String, parameters: [String] = [], value: String, group: String? = nil) {
        let prefix = group.map { "\($0)." } ?? ""
        raw = "\(prefix)\(name)\(parameters.map { ";\($0)" }.joined()):\(value)"
        self.group = group
        self.name = name.uppercased()
    }

    /// The value after the first colon outside double quotes, still escaped. Empty if there is none.
    public var value: String {
        guard let colon = valueSeparator else { return "" }
        return String(raw[raw.utf8.index(after: colon)...])
    }

    /// Everything up to and including the colon that starts the value.
    public var head: String {
        guard let colon = valueSeparator else { return raw }
        return String(raw[..<raw.utf8.index(after: colon)])
    }

    /// The first colon that isn't inside a quoted parameter. An unclosed quote hides every colon
    /// after it, so such a line has no value.
    private var valueSeparator: String.Index? {
        var quoted = false
        for index in raw.utf8.indices {
            switch raw.utf8[index] {
            case UInt8(ascii: "\""): quoted.toggle()
            case UInt8(ascii: ":") where !quoted: return index
            default: break
            }
        }
        return nil
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"):
            true
        default: false
        }
    }
}

/// Reading and writing whole documents as content lines.
public enum ContentLines {
    /// Undoes line folding, whichever line ending the document uses.
    public static func unfold(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let ending = lineEndingLength(bytes, at: index)
            if ending > 0, index + ending < bytes.count, isBlank(bytes[index + ending]) {
                index += ending + 1
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The document's unfolded lines, without blank ones.
    public static func parse(_ text: String) -> [ContentLine] {
        let bytes = Array(unfold(text).utf8)
        return bytes.split(whereSeparator: { $0 == lineFeed || $0 == carriageReturn })
            .map { String(decoding: $0, as: UTF8.self) }
            .filter { !$0.unicodeScalars.allSatisfy(\.isJavaScriptWhitespace) }
            .map(ContentLine.init(raw:))
    }

    /// Writes lines back, folded at 75 characters (RFC 6350 3.2) and never inside a character's
    /// encoding.
    public static func serialize(_ lines: [ContentLine]) -> String {
        lines.map { fold($0.raw) + "\r\n" }.joined()
    }

    private static func fold(_ raw: String) -> String {
        // Code points, not grapheme clusters: that is what the stored cards were folded by.
        let scalars = raw.unicodeScalars
        guard scalars.count > 75 else { return raw }
        var out = String.UnicodeScalarView()
        for (offset, scalar) in scalars.enumerated() {
            if offset == 75 || (offset > 75 && (offset - 75).isMultiple(of: 74)) {
                out.append(contentsOf: "\r\n ".unicodeScalars)
            }
            out.append(scalar)
        }
        return String(out)
    }

    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")

    private static func isBlank(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
    }

    private static func lineEndingLength(_ bytes: [UInt8], at index: Int) -> Int {
        switch bytes[index] {
        case lineFeed: 1
        case carriageReturn: index + 1 < bytes.count && bytes[index + 1] == lineFeed ? 2 : 1
        default: 0
        }
    }
}

/// Escaping of vCard TEXT values (RFC 6350 3.4).
public enum VCardText {
    /// Escapes a value for writing. Newlines become `\n`, so a value can't add properties.
    public static func escape(_ value: String) -> String {
        var out = ""
        var previous: Unicode.Scalar?
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case ",": out += "\\,"
            case ";": out += "\\;"
            case "\r": out += "\\n"
            case "\n": if previous != "\r" { out += "\\n" }
            default: out.unicodeScalars.append(scalar)
            }
            previous = scalar
        }
        return out
    }

    /// Joins the parts of a structured value such as N, ORG or ADR.
    public static func structured(_ parts: [String?]) -> String {
        parts.map { escape($0 ?? "") }.joined(separator: ";")
    }

    /// Splits a structured value on semicolons that aren't escaped, leaving each part escaped.
    public static func splitStructured(_ value: String) -> [String] {
        var parts: [String] = []
        var current = String.UnicodeScalarView()
        var escaped = false
        for scalar in value.unicodeScalars {
            if scalar == ";", !escaped {
                parts.append(String(current))
                current = String.UnicodeScalarView()
                continue
            }
            escaped = scalar == "\\" && !escaped
            current.append(scalar)
        }
        parts.append(String(current))
        return parts
    }

    /// Unescapes `\;` and leaves every other escape alone. ical.js doesn't unescape it in plain text
    /// properties, and it can't be done after parsing, when `\\;` and `\;` look the same.
    public static func unescapeSemicolons(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        var escaped = false
        for scalar in value.unicodeScalars {
            if escaped {
                if scalar != ";" { out.append("\\") }
                out.append(scalar)
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else {
                out.append(scalar)
            }
        }
        if escaped { out.append("\\") }
        return String(out)
    }
}
