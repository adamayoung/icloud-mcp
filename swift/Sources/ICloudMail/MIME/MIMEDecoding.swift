import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// Decoding of what mail carries: transfer encodings, charsets, `format=flowed`, RFC 2047 encoded
/// words and RFC 2231 parameters. Everything here is pure and takes untrusted sender data, so it
/// never fails: what cannot be decoded is kept as it is.
enum MIMEDecoding {
    // MARK: Transfer encodings

    /// Undoes a Content-Transfer-Encoding. The input may be cut anywhere (a partial fetch), so an
    /// incomplete base64 group or `=XX` at the end is dropped.
    static func transferDecoded(_ data: Data, encoding: String?) -> Data {
        switch encoding?.lowercased() {
        case "base64": base64Decoded(data)
        case "quoted-printable": quotedPrintableDecoded(data, header: false)
        default: data
        }
    }

    static func base64Decoded(_ data: Data) -> Data {
        var out = Data()
        var symbols = [UInt8]()
        symbols.reserveCapacity(data.count)
        func flush() {
            if let decoded = Data(base64Encoded: Data(padded(symbols))) { out += decoded }
            symbols.removeAll(keepingCapacity: true)
        }
        for byte in data {
            // Padding ends a run; mail can hold several runs, each padded on its own.
            if byte == UInt8(ascii: "=") {
                flush()
            } else if isBase64Symbol(byte) {
                symbols.append(byte)
            }
        }
        flush()
        return out
    }

    private static func isBase64Symbol(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
            true
        default: false
        }
    }

    /// Whole groups only, padded: a lone trailing symbol carries no byte and is dropped.
    private static func padded(_ symbols: [UInt8]) -> [UInt8] {
        var symbols = symbols
        if symbols.count % 4 == 1 { symbols.removeLast() }
        while symbols.count % 4 != 0 { symbols.append(UInt8(ascii: "=")) }
        return symbols
    }

    /// Quoted-printable (RFC 2045), or with `header` its "Q" form (RFC 2047) where `_` is a space.
    static func quotedPrintableDecoded(_ data: Data, header: Bool) -> Data {
        let bytes = [UInt8](data)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "_"), header {
                out.append(UInt8(ascii: " "))
            } else if byte == UInt8(ascii: "=") {
                let rest = bytes.count - index - 1
                if rest >= 2, let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2]) {
                    out.append(high << 4 | low)
                    index += 3
                    continue
                }
                // A soft line break: "=" then optional spaces and the line end.
                var end = index + 1
                while end < bytes.count, bytes[end] == UInt8(ascii: " ") || bytes[end] == UInt8(ascii: "\t") {
                    end += 1
                }
                if end < bytes.count, bytes[end] == UInt8(ascii: "\r") { end += 1 }
                if end < bytes.count, bytes[end] == UInt8(ascii: "\n") {
                    index = end + 1
                    continue
                }
                // Cut in the middle of an escape or a soft break: nothing more to decode.
                if end >= bytes.count || rest < 2 { break }
                out.append(byte)
            } else {
                out.append(byte)
            }
            index += 1
        }
        return Data(out)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    // MARK: Charsets

    /// Bytes as text in the named charset. Unknown charsets and bad bytes never fail: they fall
    /// back to UTF-8 with replacement characters.
    static func text(_ data: Data, charset: String?) -> String {
        let name = (charset ?? "utf-8").trimmingCharacters(in: .whitespaces).lowercased()
        let compact = name.filter { $0.isLetter || $0.isNumber }
        if ["utf8", "ascii", "usascii"].contains(compact) || compact.isEmpty {
            return String(decoding: data, as: UTF8.self)
        }
        if let converted = iconvToUTF8(data, from: name) {
            return String(decoding: converted, as: UTF8.self)
        }
        if let encoding = foundationEncodings[compact], let text = String(data: data, encoding: encoding) {
            return text
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// For when the C library does not know a name that Foundation does.
    private static let foundationEncodings: [String: String.Encoding] = [
        "iso88591": .isoLatin1, "latin1": .isoLatin1, "iso88592": .isoLatin2,
        "windows1250": .windowsCP1250, "windows1251": .windowsCP1251, "windows1252": .windowsCP1252,
        "cp1252": .windowsCP1252, "windows1253": .windowsCP1253, "windows1254": .windowsCP1254,
        "iso2022jp": .iso2022JP, "shiftjis": .shiftJIS, "eucjp": .japaneseEUC,
        "utf16": .utf16, "utf16le": .utf16LittleEndian, "utf16be": .utf16BigEndian,
        "macintosh": .macOSRoman,
    ]

    /// Converts with the C library's `iconv`, which knows far more charsets than Foundation does
    /// on Linux. Bytes it cannot convert become U+FFFD. Nil when it does not know the charset.
    private static func iconvToUTF8(_ data: Data, from charset: String) -> Data? {
        // Only names that look like charset names reach the C library.
        guard charset.utf8.count <= 40,
            charset.utf8.allSatisfy({
                $0 < 0x80
                    && (Character(UnicodeScalar($0)).isLetter
                        || Character(UnicodeScalar($0)).isNumber || "-_.:()".utf8.contains($0))
            })
        else { return nil }
        let descriptor = iconv_open("UTF-8", charset)
        guard let descriptor, descriptor != iconv_t(bitPattern: -1) else { return nil }
        defer { iconv_close(descriptor) }

        var input = [CChar](data.map { CChar(bitPattern: $0) })
        var output = [UInt8]()
        var buffer = [CChar](repeating: 0, count: 4096)
        let replacement: [UInt8] = [0xEF, 0xBF, 0xBD]
        input.withUnsafeMutableBufferPointer { source in
            var inPointer = source.baseAddress
            var inLeft = source.count
            while inLeft > 0 {
                let written = buffer.withUnsafeMutableBufferPointer { target -> Int in
                    var outPointer = target.baseAddress
                    var outLeft = target.count
                    let result = iconv(descriptor, &inPointer, &inLeft, &outPointer, &outLeft)
                    let count = target.count - outLeft
                    if result == -1, errno != E2BIG {
                        // A byte that is not in the charset, or a sequence cut short: skip one byte.
                        if inLeft > 0 {
                            inPointer = inPointer?.advanced(by: 1)
                            inLeft -= 1
                        }
                        return -(count + 1)
                    }
                    return count
                }
                if written < 0 {
                    output.append(contentsOf: buffer[..<(-written - 1)].map { UInt8(bitPattern: $0) })
                    output.append(contentsOf: replacement)
                } else {
                    output.append(contentsOf: buffer[..<written].map { UInt8(bitPattern: $0) })
                }
            }
        }
        return Data(output)
    }

    // MARK: format=flowed

    /// Joins the soft line breaks of `format=flowed` text (RFC 3676): a line that ends in a space
    /// continues on the next. With `delSp` that space is dropped. Space-stuffing is removed and
    /// the signature separator `-- ` is never joined.
    static func unflowed(_ text: String, delSp: Bool) -> String {
        var out = ""
        var pending = false
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false)
        {
            var line = Substring(raw)
            let quoted = line.first == ">"
            if !quoted, line.first == " " { line = line.dropFirst() }
            if pending, quoted { out += "\n" }
            let soft = line.last == " " && line != "-- " && !quoted
            if soft, delSp { line = line.dropLast() }
            out += line
            pending = soft
            if !soft { out += "\n" }
        }
        // The split leaves one line break more than the text had, unless it ended mid-paragraph.
        if out.hasSuffix("\n"), !text.hasSuffix("\n") { out.removeLast() }
        return out
    }

    // MARK: Headers

    /// Decodes RFC 2047 encoded words (`=?utf-8?B?...?=`) in a header value. White space between
    /// two encoded words is dropped, as the RFC says.
    static func decodedWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = /=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?=/
        var out = ""
        var position = value.startIndex
        var afterWord = false
        var run: (charset: String, bytes: Data)?

        func flush() {
            if let pending = run { out += text(pending.bytes, charset: pending.charset) }
            run = nil
        }
        for match in value.matches(of: pattern) {
            let gap = value[position..<match.range.lowerBound]
            if !(afterWord && gap.allSatisfy(\.isWhitespace)) {
                flush()
                out += gap
            }
            // Drop a language tag: `utf-8*en`.
            let charset = String(match.output.1.prefix { $0 != "*" }).lowercased()
            let payload = Data(match.output.3.utf8)
            let bytes =
                match.output.2.lowercased() == "b"
                ? base64Decoded(payload) : quotedPrintableDecoded(payload, header: true)
            // Adjacent words in one charset may split a character between them: decode together.
            if let pending = run, pending.charset == charset {
                run = (charset, pending.bytes + bytes)
            } else {
                flush()
                run = (charset, bytes)
            }
            position = match.range.upperBound
            afterWord = true
        }
        flush()
        out += value[position...]
        return out
    }

    /// Resolves RFC 2231 parameters (`filename*=utf-8''na%C3%AFve.txt`, `filename*0=`...) and
    /// RFC 2047 words in plain ones. Keys come back lower case without their `*` suffixes.
    static func decodedParameters(_ raw: [(name: String, value: String)]) -> [String: String] {
        var plain: [String: String] = [:]
        var pieces: [String: [(index: Int, encoded: Bool, value: String)]] = [:]
        for (name, value) in raw {
            let key = name.lowercased()
            guard let star = key.firstIndex(of: "*") else {
                plain[key] = decodedWords(value)
                continue
            }
            let base = String(key[..<star])
            let suffix = key[key.index(after: star)...]
            let encoded = key.hasSuffix("*")
            let index = Int(suffix.prefix { $0.isNumber }) ?? 0
            pieces[base, default: []].append((index, encoded, value))
        }
        for (base, parts) in pieces {
            let ordered = parts.sorted { $0.index < $1.index }
            var charset = "utf-8"
            var bytes = Data()
            for (position, piece) in ordered.enumerated() {
                var value = Substring(piece.value)
                guard piece.encoded else {
                    bytes += Data(value.utf8)
                    continue
                }
                // The first piece starts with charset'language'.
                if position == 0 {
                    let fields = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if fields.count == 3 {
                        if !fields[0].isEmpty { charset = String(fields[0]) }
                        value = fields[2]
                    }
                }
                bytes += percentDecoded(value)
            }
            // The extended form wins over a plain parameter of the same name.
            plain[base] = text(bytes, charset: charset)
        }
        return plain
    }

    private static func percentDecoded(_ value: Substring) -> Data {
        let bytes = [UInt8](value.utf8)
        var out = [UInt8]()
        var index = 0
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
                let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2])
            {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return Data(out)
    }
}
