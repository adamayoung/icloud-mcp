import Foundation

/// A refused request, as RFC 6749 names it. `description` is shown to the client.
struct OAuthFailure: Error, Equatable {
    var code: String
    var description: String

    /// `server_error` is the server's fault; everything else is the request's.
    var status: Int { code == "server_error" ? 500 : 400 }

    var json: JSONText {
        .object([
            (key: "error", value: .string(code)), (key: "error_description", value: .string(description)),
        ])
    }

    static func invalidRequest(_ text: String) -> OAuthFailure {
        .init(code: "invalid_request", description: text)
    }
    static func invalidClient(_ text: String) -> OAuthFailure {
        .init(code: "invalid_client", description: text)
    }
    static func invalidGrant(_ text: String) -> OAuthFailure {
        .init(code: "invalid_grant", description: text)
    }
    static func invalidTarget(_ text: String) -> OAuthFailure {
        .init(code: "invalid_target", description: text)
    }
    static func invalidClientMetadata(_ text: String) -> OAuthFailure {
        .init(code: "invalid_client_metadata", description: text)
    }
    static func serverError(_ text: String = "Internal Server Error") -> OAuthFailure {
        .init(code: "server_error", description: text)
    }
    static func tooManyRequests(_ what: String) -> OAuthFailure {
        .init(code: "too_many_requests", description: "You have exceeded the rate limit for \(what) requests")
    }
    static func methodNotAllowed(_ method: String) -> OAuthFailure {
        .init(
            code: "method_not_allowed", description: "The method \(method) is not allowed for this endpoint")
    }
}

/// What is wrong with a request's fields, written as the TypeScript server's schema library
/// writes it, so a client that shows or matches the description sees the same text.
struct Issues {
    private(set) var list: [JSONText] = []

    var isEmpty: Bool { list.isEmpty }

    /// The `error_description`: the issues as indented JSON.
    var description: String { JSONText.array(list).pretty }

    private static func path(_ path: [JSONText]) -> (key: String, value: JSONText) {
        (key: "path", value: .array(path))
    }

    mutating func wrongType(expected: String, received: String, at path: [JSONText] = []) {
        list.append(
            .object([
                (key: "expected", value: .string(expected)),
                (key: "code", value: .string("invalid_type")),
                Self.path(path),
                (key: "message", value: .string("Invalid input: expected \(expected), received \(received)")),
            ])
        )
    }

    mutating func notLiteral(_ value: String, at path: [JSONText] = []) {
        list.append(
            .object([
                (key: "code", value: .string("invalid_value")),
                (key: "values", value: .strings([value])),
                Self.path(path),
                (key: "message", value: .string("Invalid input: expected \"\(value)\"")),
            ])
        )
    }

    mutating func notURL(at path: [JSONText], thenUnparseable: Bool = false) {
        list.append(
            .object([
                (key: "code", value: .string("invalid_format")),
                (key: "format", value: .string("url")),
                Self.path(path),
                (key: "message", value: .string("Invalid URL")),
            ])
        )
        if thenUnparseable {
            list.append(
                .object([
                    (key: "code", value: .string("custom")),
                    (key: "message", value: .string("URL must be parseable")),
                    (key: "fatal", value: .bool(true)),
                    Self.path(path),
                ])
            )
        }
    }

    mutating func custom(_ message: String, at path: [JSONText] = []) {
        list.append(
            .object([
                (key: "code", value: .string("custom")),
                Self.path(path),
                (key: "message", value: .string(message)),
            ])
        )
    }

    // MARK: Form fields

    /// A required text field of a form or query string.
    mutating func text(_ form: FormFields, _ name: String) -> String? {
        switch form[name] {
        case .text(let value): return value
        case .missing: wrongType(expected: "string", received: "undefined", at: [.string(name)])
        case .list: wrongType(expected: "string", received: "array", at: [.string(name)])
        }
        return nil
    }

    /// An optional text field of a form or query string.
    mutating func optionalText(_ form: FormFields, _ name: String) -> String? {
        switch form[name] {
        case .text(let value): return value
        case .missing: break
        case .list: wrongType(expected: "string", received: "array", at: [.string(name)])
        }
        return nil
    }

    /// A field that must hold exactly `value`.
    mutating func literal(_ form: FormFields, _ name: String, _ value: String) {
        if case .text(value) = form[name] { return }
        notLiteral(value, at: [.string(name)])
    }

    /// An optional field that must be a URL when present.
    mutating func optionalURL(_ form: FormFields, _ name: String) -> String? {
        guard let value = optionalText(form, name) else { return nil }
        guard URLText.isURL(value) else {
            notURL(at: [.string(name)])
            return nil
        }
        return value
    }
}

/// What counts as a URL where the TypeScript server only asks "does this parse as one".
enum URLText {
    private static let special: Set<String> = ["http", "https", "ws", "wss", "ftp", "file"]
    private static let unsafe: Set<String> = ["javascript", "data", "vbscript"]

    /// The scheme, lower case, when `text` starts with one.
    static func scheme(_ text: String) -> String? {
        guard let colon = text.firstIndex(of: ":"), let first = text.first, first.isASCII, first.isLetter
        else { return nil }
        let scheme = text[..<colon]
        guard scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }) else {
            return nil
        }
        return scheme.lowercased()
    }

    /// Whether a browser's `URL` would take `text`, near enough: a scheme, and for the schemes
    /// that need a host, one without spaces. `WebURL` is stricter and decides what is then used.
    static func isURL(_ text: String) -> Bool {
        guard let scheme = scheme(text) else { return false }
        guard special.contains(scheme) else { return true }
        let rest = text.dropFirst(scheme.count + 1).drop { $0 == "/" || $0 == "\\" }
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != "\\" }
        let host = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        return !host.isEmpty && !host.contains { $0.isWhitespace } && host != ":"
    }

    /// A URL whose scheme could run script when followed.
    static func isUnsafe(_ text: String) -> Bool {
        scheme(text).map(unsafe.contains) ?? false
    }
}

extension String {
    /// The first `count` UTF-16 code units, which is what JavaScript's `slice(0, count)` keeps.
    func utf16Prefix(_ count: Int) -> String {
        utf16.count <= count ? self : String(decoding: Array(utf16.prefix(count)), as: UTF16.self)
    }
}
