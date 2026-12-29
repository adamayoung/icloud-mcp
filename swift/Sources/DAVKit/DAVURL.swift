public import Foundation
public import ICloudCore

/// URL handling for DAV answers, where hrefs are paths or full URLs and iCloud writes an explicit
/// `:443`.
public enum DAVURL {
    /// Resolves an href against the URL that answered and drops a default port and the case of the
    /// scheme and host, so that two spellings of one address compare equal as text.
    public static func resolve(_ href: String, against base: URL) -> URL? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed, relativeTo: base)?.absoluteURL else { return nil }
        return normalise(url)
    }

    /// The same address in one spelling: lower case scheme and host, no default port.
    public static func normalise(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: true) else {
            return url
        }
        parts.scheme = parts.scheme?.lowercased()
        if let host = parts.percentEncodedHost { parts.percentEncodedHost = host.lowercased() }
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) {
            parts.port = nil
        }
        return parts.url ?? url
    }

    /// The host for a connection check to report, with the port when it isn't the scheme's own.
    public static func host(of url: URL) -> String? {
        let url = normalise(url)
        return url.host(percentEncoded: false).map { host in url.port.map { "\(host):\($0)" } ?? host }
    }

    /// The URL with a path that ends in `/`, as a collection's does.
    public static func collection(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: true),
            !parts.percentEncodedPath.hasSuffix("/")
        else { return url }
        parts.percentEncodedPath += "/"
        return parts.url ?? url
    }

    /// The collection a resource is in: its URL up to and including the last `/`.
    public static func parent(of url: URL) -> URL? {
        let text = url.absoluteString
        guard let slash = text.lastIndex(of: "/") else { return nil }
        return URL(string: String(text[...slash]))
    }

    /// The percent-encoded path, as a multiget href wants it.
    public static func path(of url: URL) -> String {
        URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path
    }

    /// Throws unless `url` is a single resource inside `home`: under the home's address, no query or
    /// fragment, no `.` or `..` segment, and not a collection. With `depth`, it must also sit exactly
    /// that many segments below the home (2 for `<calendar>/<event>.ics`).
    ///
    /// Every write is checked with this, so no id from a caller can point a PUT or DELETE at
    /// something outside the user's own calendars or address book.
    public static func requireResource(
        _ url: URL,
        inside home: URL,
        depth: Int? = nil,
        refusal: String
    ) throws(ICloudError) {
        let target = url.absoluteString
        let base = collection(home).absoluteString
        guard target.hasPrefix(base) else { throw .refused(refusal) }
        let rest = target.dropFirst(base.count)
        guard !rest.isEmpty, !rest.contains("?"), !rest.contains("#"), !rest.hasSuffix("/") else {
            throw .refused(refusal)
        }
        let segments = rest.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            let plain = segment.removingPercentEncoding ?? String(segment)
            guard !segment.isEmpty, plain != ".", plain != "..", !plain.contains("/") else {
                throw .refused(refusal)
            }
        }
        if let depth, segments.count != depth { throw .refused(refusal) }
    }
}
