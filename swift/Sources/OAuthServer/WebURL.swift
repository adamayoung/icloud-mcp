import Foundation

/// An `http` or `https` URL split the way a browser's `URL` splits it, with the few operations
/// the OAuth flow needs: compare origins, read the host and path, and set query parameters.
///
/// Foundation's `URL` disagrees with browsers about what parses and how it is written back, and
/// the redirect a client receives has to be the same text the TypeScript server would send, so
/// this is done by hand. It is deliberately narrower than a browser: anything it can't read
/// plainly (other schemes, user names, odd characters in the host) is not a URL here.
struct WebURL: Equatable {
    /// `http` or `https`, lower case.
    var scheme: String
    /// Lower case. An IPv6 address keeps its brackets.
    var hostname: String
    /// Nil when absent or the scheme's default.
    var port: Int?
    /// Starts with `/`.
    var pathname: String
    /// Without the `?`. Nil when there is none; a bare `?` gives an empty string.
    var query: String?
    /// Without the `#`. Nil when there is none.
    var fragment: String?

    init?(_ text: String) {
        guard text.utf8.count <= 8192, text.unicodeScalars.allSatisfy(Self.isPlain) else { return nil }
        guard let colon = text.range(of: "://") else { return nil }
        let scheme = text[..<colon.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        var rest = text[colon.upperBound...]

        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hash)...])
            rest = rest[..<hash]
        }
        if let mark = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: mark)...])
            rest = rest[..<mark]
        }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let authority = rest[..<slash]
        guard !authority.contains("@") else { return nil }
        let path = String(rest[slash...])

        var host = authority
        var port: Int?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = authority[...close]
            let after = authority[authority.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return nil }
                guard let parsed = Self.port(after.dropFirst()) else { return nil }
                port = parsed
            }
            guard host.dropFirst().dropLast().allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }),
                host.count > 2
            else { return nil }
        } else {
            if let mark = authority.lastIndex(of: ":") {
                host = authority[..<mark]
                guard let parsed = Self.port(authority[authority.index(after: mark)...]) else { return nil }
                port = parsed
            }
            guard !host.isEmpty,
                host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") })
            else { return nil }
        }

        self.scheme = scheme
        hostname = host.lowercased()
        self.port = port == (scheme == "https" ? 443 : 80) ? nil : port
        pathname = path.isEmpty ? "/" : path
    }

    /// No spaces, control characters or backslashes, which browsers rewrite or strip.
    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value > 0x20 && scalar.value != 0x7F && scalar != "\\"
    }

    /// An empty port is the default one, as in `http://localhost:/`.
    private static func port(_ text: Substring) -> Int?? {
        if text.isEmpty { return .some(nil) }
        guard text.count <= 5, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text),
            value <= 65535
        else { return nil }
        return .some(value)
    }

    /// `hostname`, with the port when it isn't the default.
    var host: String { port.map { "\(hostname):\($0)" } ?? hostname }

    var origin: String { "\(scheme)://\(host)" }

    var href: String {
        origin + pathname + (query.map { "?\($0)" } ?? "") + (fragment.map { "#\($0)" } ?? "")
    }

    /// Sets query parameters as `url.searchParams.set` does, in order: the first parameter of
    /// that name takes the value and any others of that name go. The whole query is written
    /// again in form encoding, as a browser does once `searchParams` is touched.
    mutating func setQuery(_ parameters: KeyValuePairs<String, String>) {
        var pairs = FormFields.pairs(query ?? "")
        for (name, value) in parameters {
            if let first = pairs.firstIndex(where: { $0.name == name }) {
                pairs[first].value = value
                var seen = false
                pairs.removeAll { pair in
                    guard pair.name == name else { return false }
                    defer { seen = true }
                    return seen
                }
            } else {
                pairs.append((name: name, value: value))
            }
        }
        query = FormFields.encode(pairs)
    }
}

/// `application/x-www-form-urlencoded` text: a query string or a form body.
struct FormFields {
    private var values: [String: [String]] = [:]

    init(_ text: String) {
        for pair in Self.pairs(text) { values[pair.name, default: []].append(pair.value) }
    }

    /// What Express hands a handler for one name: nothing, text, or a list when the name repeats.
    enum Field {
        case missing
        case text(String)
        case list
    }

    subscript(name: String) -> Field {
        guard let found = values[name], let first = found.first else { return .missing }
        return found.count == 1 ? .text(first) : .list
    }

    var isEmpty: Bool { values.isEmpty }

    mutating func setIfMissing(_ name: String, _ value: String) {
        if values[name] == nil { values[name] = [value] }
    }

    static func pairs(_ text: String) -> [(name: String, value: String)] {
        text.split(separator: "&", omittingEmptySubsequences: true).map { part in
            let pieces = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (name: decode(pieces[0]), value: pieces.count > 1 ? decode(pieces[1]) : "")
        }
    }

    /// `+` is a space; a `%` that doesn't start two hex digits is kept as it is; bytes that
    /// aren't UTF-8 become U+FFFD.
    static func decode(_ text: Substring) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var rest = text.utf8[...]
        while let byte = rest.first {
            rest = rest.dropFirst()
            if byte == UInt8(ascii: "+") {
                bytes.append(UInt8(ascii: " "))
            } else if byte == UInt8(ascii: "%"), rest.count >= 2,
                let high = Character(Unicode.Scalar(rest[rest.startIndex])).hexDigitValue,
                let low = Character(Unicode.Scalar(rest[rest.index(after: rest.startIndex)])).hexDigitValue
            {
                bytes.append(UInt8(high * 16 + low))
                rest = rest.dropFirst(2)
            } else {
                bytes.append(byte)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func encode(_ pairs: [(name: String, value: String)]) -> String {
        pairs.map { "\(encode($0.name))=\(encode($0.value))" }.joined(separator: "&")
    }

    /// The form encoding browsers write: letters, digits and `*-._` stay, a space is `+`, every
    /// other byte is `%XX`.
    static func encode(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "*"), UInt8(ascii: "-"),
                UInt8(ascii: "."),
                UInt8(ascii: "_"):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: " "): out += "+"
            default:
                let hex = String(byte, radix: 16, uppercase: true)
                out += "%" + (hex.count == 1 ? "0" : "") + hex
            }
        }
        return out
    }
}

extension WebURL {
    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "[::1]"]

    var isLoopback: Bool { Self.loopbackHosts.contains(hostname) }
}
