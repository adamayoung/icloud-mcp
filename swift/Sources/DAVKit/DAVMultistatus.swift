public import Foundation

/// One `response` of a `207 Multi-Status` answer.
public struct DAVResponseItem: Sendable, Equatable {
    /// The `href` as the server wrote it. Resolve it against ``DAVMultistatus/url``.
    public var href: String
    /// Properties from the `200 OK` propstats only.
    public var properties: [DAVXMLElement]
    /// The response's own status (sync-collection uses 404 for removed members), if it has one.
    public var status: Int?

    public init(href: String, properties: [DAVXMLElement] = [], status: Int? = nil) {
        self.href = href
        self.properties = properties
        self.status = status
    }

    /// The property with this local name. When a name comes twice, the last one counts.
    public func property(_ name: String) -> DAVXMLElement? {
        properties.last { $0.name == name }
    }

    /// The text of a property, or nil when the property is missing.
    public func text(_ name: String) -> String? {
        property(name)?.text
    }
}

/// A parsed `207 Multi-Status` answer.
public struct DAVMultistatus: Sendable, Equatable {
    /// The URL that answered, after any redirects. Relative hrefs resolve against it.
    public var url: URL
    public var responses: [DAVResponseItem]
    /// The collection's new sync token, in the answer to a sync-collection report.
    public var syncToken: String?

    public init(url: URL, responses: [DAVResponseItem] = [], syncToken: String? = nil) {
        self.url = url
        self.responses = responses
        self.syncToken = syncToken
    }

    /// The absolute URL of a response.
    public func url(of response: DAVResponseItem) -> URL? {
        DAVURL.resolve(response.href, against: url)
    }

    /// Parses a body, or returns nil when it is not a multistatus document.
    public static func parse(_ body: Data, from url: URL) -> DAVMultistatus? {
        guard let root = DAVXMLElement.parse(body), root.name == "multistatus" else { return nil }
        var responses: [DAVResponseItem] = []
        for response in root.all("response") {
            guard let href = response.first("href")?.text else { continue }
            var properties: [DAVXMLElement] = []
            for propstat in response.all("propstat") where isOK(propstat.first("status")?.text) {
                properties += propstat.first("prop")?.children ?? []
            }
            responses.append(
                DAVResponseItem(
                    href: href,
                    properties: properties,
                    status: statusCode(response.first("status")?.text)
                ))
        }
        return DAVMultistatus(url: url, responses: responses, syncToken: root.first("sync-token")?.text)
    }

    /// Whether a propstat status line such as `HTTP/1.1 200 OK` says 200.
    private static func isOK(_ status: String?) -> Bool {
        guard let status else { return false }
        return status.split(whereSeparator: { $0.isWhitespace }).contains("200")
    }

    /// The code of a status line that starts `HTTP/1.1 404`.
    private static func statusCode(_ status: String?) -> Int? {
        guard let status else { return nil }
        let parts = status.split(whereSeparator: { $0.isWhitespace })
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1].utf8.count == 3 else { return nil }
        return Int(parts[1])
    }
}
