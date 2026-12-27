/// Turns HTML into readable plain text. Shared because both mail bodies and HTML attachments need
/// it, and the iCloud modules may not import each other.
///
/// All of it takes text from strangers: every function is linear in its input, and markup nested
/// or laid out to blow up in size is flattened instead.
public enum PlainText {
    /// An HTML document or fragment as plain text, already tidied. Links keep their address in
    /// brackets, tables keep their columns, and images, styles and scripts are dropped.
    public static func fromHTML(_ html: String) -> String {
        let document = HTMLParser.parse(Array(html.utf16.prefix(longestHTML)))
        var renderer = HTMLRenderer(document: document)
        return String(decoding: tidy(renderer.render()), as: UTF16.self)
    }

    /// Normalises line endings, drops invisible padding and collapses long runs of blank lines. A
    /// lone zero-width joiner or non-joiner between visible characters stays: emoji and some
    /// scripts need it.
    public static func tidy(_ text: String) -> String {
        String(decoding: tidy(Array(text.utf16)), as: UTF16.self)
    }

    /// The HTML without what never shows as text: comments, styles, scripts and the data of
    /// embedded `data:` images. For mail too big to convert whole, where these are most of the size.
    public static func strippingHiddenMarkup(_ html: String) -> String {
        let source = Array(html.utf16)
        return String(decoding: droppingEmbeddedData(droppingHiddenBlocks(source)), as: UTF16.self)
    }

    /// The most HTML that is converted, in UTF-16 units. The rest is ignored.
    static let longestHTML = 1 << 24
}

// MARK: Tidying

extension PlainText {
    static func tidy(_ text: Units) -> Units {
        let visible = droppingInvisible(normalisingNewlines(text))
        var result = Units()
        result.reserveCapacity(visible.count)
        for unit in visible {
            if unit == .newline {
                while let last = result.last, last != .newline, last.isScriptSpace { result.removeLast() }
                if result.count >= 2, result.suffix(2).allSatisfy({ $0 == .newline }) { continue }
            }
            result.append(unit)
        }
        while result.last?.isScriptSpace == true { result.removeLast() }
        return Units(result.drop { $0.isScriptSpace })
    }

    private static func normalisingNewlines(_ text: Units) -> Units {
        var result = Units()
        result.reserveCapacity(text.count)
        var previous: UInt16?
        for unit in text {
            if unit == .carriageReturn {
                result.append(.newline)
            } else if unit != .newline || previous != .carriageReturn {
                result.append(unit)
            }
            previous = unit
        }
        return result
    }

    private static func droppingInvisible(_ text: Units) -> Units {
        var result = Units()
        result.reserveCapacity(text.count)
        var index = 0
        while index < text.count {
            guard text[index].isInvisible else {
                result.append(text[index])
                index += 1
                continue
            }
            let start = index
            while index < text.count, text[index].isInvisible { index += 1 }
            let isLoneJoiner =
                index - start == 1
                && (text[start] == .zeroWidthJoiner || text[start] == .zeroWidthNonJoiner)
            if isLoneJoiner, start > 0, !text[start - 1].isScriptSpace,
                index < text.count, !text[index].isScriptSpace
            {
                result.append(text[start])
            }
        }
        return result
    }
}

// MARK: Hidden markup

extension PlainText {
    private static func droppingHiddenBlocks(_ html: Units) -> Units {
        var result = Units()
        result.reserveCapacity(html.count)
        var index = 0
        while index < html.count {
            if html[index] == .lessThan, let end = endOfHiddenBlock(html, at: index) {
                index = end
            } else {
                result.append(html[index])
                index += 1
            }
        }
        return result
    }

    /// The end of the comment, style or script that starts at `start`, or nil when none does. One
    /// that is never closed runs to the end of the input.
    private static func endOfHiddenBlock(_ html: Units, at start: Int) -> Int? {
        if html.matches("<!--", at: start) {
            var index = start + 4
            while let hyphen = html.firstIndex(of: .hyphen, from: index) {
                if html.matches("-->", at: hyphen) { return hyphen + 3 }
                index = hyphen + 1
            }
            return html.count
        }
        for (open, close) in [("<style", "</style"), ("<script", "</script")]
            as [(StaticString, StaticString)]
        where html.matches(open, at: start) {
            let afterName = start + open.utf8CodeUnitCount
            if afterName < html.count, html[afterName].isASCIIAlphanumeric || html[afterName] == .underscore {
                return nil
            }
            var index = afterName
            while let tag = html.firstIndex(of: .lessThan, from: index) {
                index = tag + 1
                guard html.matches(close, at: tag) else { continue }
                var end = tag + close.utf8CodeUnitCount
                while end < html.count, html[end].isScriptSpace { end += 1 }
                if end < html.count, html[end] == .greaterThan { return end + 1 }
            }
            return html.count
        }
        return nil
    }

    private static func droppingEmbeddedData(_ html: Units) -> Units {
        let marker: StaticString = ";base64,"
        var result = Units()
        result.reserveCapacity(html.count)
        var index = 0
        while index < html.count {
            guard html[index] == .semicolon, html.matches(marker, at: index) else {
                result.append(html[index])
                index += 1
                continue
            }
            let dataStart = index + marker.utf8CodeUnitCount
            var end = dataStart
            while end < html.count, isBase64(html[end]) { end += 1 }
            if end > dataStart {
                result.append(contentsOf: "\(marker)".utf16)
            } else {
                result.append(contentsOf: html[index..<dataStart])
            }
            index = end
        }
        return result
    }

    private static func isBase64(_ unit: UInt16) -> Bool {
        unit.isASCIIAlphanumeric || unit == 0x2B || unit == .slash || unit == .equals
            || unit == .carriageReturn || unit == .newline
    }
}
