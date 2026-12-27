/// The code works on UTF-16 units because the limits, widths and indexes of the TypeScript server
/// count them, and because it keeps every step linear on hostile input.
typealias Units = [UInt16]

extension UInt16 {
    static let tab: UInt16 = 0x09
    static let newline: UInt16 = 0x0A
    static let formFeed: UInt16 = 0x0C
    static let carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let exclamation: UInt16 = 0x21
    static let doubleQuote: UInt16 = 0x22
    static let hash: UInt16 = 0x23
    static let ampersand: UInt16 = 0x26
    static let singleQuote: UInt16 = 0x27
    static let hyphen: UInt16 = 0x2D
    static let slash: UInt16 = 0x2F
    static let semicolon: UInt16 = 0x3B
    static let lessThan: UInt16 = 0x3C
    static let equals: UInt16 = 0x3D
    static let greaterThan: UInt16 = 0x3E
    static let question: UInt16 = 0x3F
    static let openBracket: UInt16 = 0x5B
    static let underscore: UInt16 = 0x5F
    static let zeroWidthSpace: UInt16 = 0x200B
    static let zeroWidthNonJoiner: UInt16 = 0x200C
    static let zeroWidthJoiner: UInt16 = 0x200D

    var isASCIIDigit: Bool { (0x30...0x39).contains(self) }

    var isASCIILetter: Bool { (0x41...0x5A).contains(self) || (0x61...0x7A).contains(self) }

    var isASCIIAlphanumeric: Bool { isASCIIDigit || isASCIILetter }

    var asciiLowercased: UInt16 { (0x41...0x5A).contains(self) ? self + 0x20 : self }

    /// Whitespace inside a tag.
    var isTagSpace: Bool {
        self == .space || self == .newline || self == .tab || self == .formFeed || self == .carriageReturn
    }

    /// Whitespace that collapses between words of HTML text. A no-break space doesn't.
    var isCollapsible: Bool { isTagSpace || self == .zeroWidthSpace }

    /// What JavaScript's `\s` matches.
    var isScriptSpace: Bool {
        switch self {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            true
        default: false
        }
    }

    /// Characters that show nothing: zero-width spaces and joiners, the word joiner, soft hyphen,
    /// combining grapheme joiner and BOM.
    var isInvisible: Bool {
        switch self {
        case 0xAD, 0x34F, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF: true
        default: false
        }
    }
}

extension Units {
    /// Whether the lowercase ASCII `word` stands at `index`, in any case.
    func matches(_ word: StaticString, at index: Int) -> Bool {
        let length = word.utf8CodeUnitCount
        guard index >= 0, index + length <= count else { return false }
        return word.withUTF8Buffer { bytes in
            for offset in 0..<length where self[index + offset].asciiLowercased != UInt16(bytes[offset]) {
                return false
            }
            return true
        }
    }

    func firstIndex(of unit: UInt16, from start: Int) -> Int? {
        var index = start
        while index < count {
            if self[index] == unit { return index }
            index += 1
        }
        return nil
    }

    func trimmingNewlines() -> ArraySlice<UInt16> {
        var slice = self[...]
        while slice.first == .newline { slice.removeFirst() }
        while slice.last == .newline { slice.removeLast() }
        return slice
    }
}
