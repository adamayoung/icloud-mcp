/// Reads character references such as `&amp;`, `&#8217;` and the unterminated `&nbsp`.
enum HTMLEntity {
    /// The reference at `start`, which holds the `&`, or nil when it is an ordinary ampersand.
    static func read(_ source: Units, at start: Int, inAttribute: Bool) -> (text: Units, end: Int)? {
        guard start + 1 < source.count else { return nil }
        return source[start + 1] == .hash
            ? readNumeric(source, from: start + 2)
            : readNamed(source, from: start + 1, inAttribute: inAttribute)
    }

    private static func readNumeric(_ source: Units, from start: Int) -> (text: Units, end: Int)? {
        var index = start
        let isHex = index < source.count && source[index].asciiLowercased == 0x78
        if isHex { index += 1 }
        let digits = index
        var value: UInt32 = 0
        while index < source.count, let digit = hexDigit(source[index]), isHex || digit < 10 {
            // Stop growing once it is past every real character, so it can't overflow.
            if value <= 0x10FFFF { value = value * (isHex ? 16 : 10) + digit }
            index += 1
        }
        guard index > digits else { return nil }
        if index < source.count, source[index] == .semicolon { index += 1 }
        let scalar = Unicode.Scalar(windows1252[value] ?? value) ?? "\u{FFFD}"
        return (Units(String(Character(scalar)).utf16), index)
    }

    private static func hexDigit(_ unit: UInt16) -> UInt32? {
        switch unit {
        case 0x30...0x39: UInt32(unit) - 0x30
        case 0x41...0x46: UInt32(unit) - 0x41 + 10
        case 0x61...0x66: UInt32(unit) - 0x61 + 10
        default: nil
        }
    }

    private static func readNamed(
        _ source: Units, from start: Int, inAttribute: Bool
    ) -> (text: Units, end: Int)? {
        var end = start
        while end < source.count, end - start < EntityTable.longestName, source[end].isASCIIAlphanumeric {
            end += 1
        }
        guard end > start else { return nil }
        if end < source.count, source[end] == .semicolon,
            let text = EntityTable.named[String(decoding: source[start..<end], as: UTF16.self)]
        {
            return (text, end + 1)
        }
        end = min(end, start + EntityTable.longestWithoutSemicolon)
        while end > start {
            let name = String(decoding: source[start..<end], as: UTF16.self)
            if EntityTable.withoutSemicolon.contains(name) {
                // `?a=1&copy=2` in a link is a parameter, not a copyright sign.
                if inAttribute, end < source.count, source[end] == .equals || source[end].isASCIIAlphanumeric
                {
                    return nil
                }
                return EntityTable.named[name].map { ($0, end) }
            }
            end -= 1
        }
        return nil
    }

    /// Numbers that old mail means as Windows-1252, and zero, which isn't a character.
    private static let windows1252: [UInt32: UInt32] = [
        0: 0xFFFD, 128: 0x20AC, 130: 0x201A, 131: 0x192, 132: 0x201E, 133: 0x2026, 134: 0x2020,
        135: 0x2021, 136: 0x2C6, 137: 0x2030, 138: 0x160, 139: 0x2039, 140: 0x152, 142: 0x17D,
        145: 0x2018, 146: 0x2019, 147: 0x201C, 148: 0x201D, 149: 0x2022, 150: 0x2013, 151: 0x2014,
        152: 0x2DC, 153: 0x2122, 154: 0x161, 155: 0x203A, 156: 0x153, 158: 0x17E, 159: 0x178,
    ]
}
