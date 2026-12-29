public import Foundation
public import ICloudCore

/// Which iCloud DAV service a client talks to, and the few names that differ between them.
public struct DAVService: Sendable, Equatable {
    /// How errors name the service, such as `iCloud Calendar`.
    public var name: String
    /// The principal's property that holds the home, such as `calendar-home-set`.
    var homeSet: String
    /// The namespace of that property and of the multiget report.
    var namespace: String
    /// The multiget report's element, such as `calendar-multiget`.
    var multiget: String
    /// The property a multiget returns the resource in, such as `calendar-data`.
    var dataProperty: String
    /// The media type a resource is written with.
    var contentType: String

    /// CalDAV, for calendars and events.
    public static let calendar = DAVService(
        name: "iCloud Calendar",
        homeSet: "calendar-home-set",
        namespace: "urn:ietf:params:xml:ns:caldav",
        multiget: "calendar-multiget",
        dataProperty: "calendar-data",
        contentType: "text/calendar; charset=utf-8"
    )

    /// CardDAV, for contacts.
    public static let contacts = DAVService(
        name: "iCloud Contacts",
        homeSet: "addressbook-home-set",
        namespace: "urn:ietf:params:xml:ns:carddav",
        multiget: "addressbook-multiget",
        dataProperty: "address-data",
        contentType: "text/vcard; charset=utf-8"
    )

    /// The namespace declarations for a request body: `d` is DAV, `s` is this service's namespace.
    public var namespaces: String { "xmlns:d=\"DAV:\" xmlns:s=\"\(namespace)\"" }

    func start(in endpoints: ICloudEndpoints) -> URL {
        self == .calendar ? endpoints.calDAV : endpoints.cardDAV
    }
}

/// How deep a PROPFIND or REPORT looks: the resource itself, or its members too.
public enum DAVDepth: String, Sendable {
    case resource = "0"
    case members = "1"
}

/// What a sync-collection report says changed since a sync token (RFC 6578).
public enum DAVSyncResult: Sendable, Equatable {
    /// iCloud no longer accepts the token, so the caller starts over.
    case expired
    case changes(token: String, changed: [URL], removed: [URL])
}

/// The words a failed write is reported with. They are the caller's, since only it knows what was
/// being written and which tool reads it back.
public struct DAVWriteMessages: Sendable, Equatable {
    /// The resource is not at the version the preview read (a failed `If-Match`).
    public var changed: String
    /// A create found the resource already there (a failed `If-None-Match`).
    public var exists: String
    /// Added after "the change may or may not have been saved.", to say how to check.
    public var checkHint: String
    /// The URL is not a single resource in the user's own home.
    public var outsideHome: String

    public init(changed: String, exists: String, checkHint: String, outsideHome: String) {
        self.changed = changed
        self.exists = exists
        self.checkHint = checkHint
        self.outsideHome = outsideHome
    }
}

/// A file downloaded with ``DAVClient/download(_:maxBytes:)``.
public struct DAVDownload: Sendable, Equatable {
    public var data: Data
    public var contentType: String?

    public init(data: Data, contentType: String?) {
        self.data = data
        self.contentType = contentType
    }
}

/// A WebDAV client for one iCloud service and one tool call's credentials.
///
/// Reads send only PROPFIND and REPORT, plus GET for ``download(_:maxBytes:)``. The two writes,
/// ``put(_:body:precondition:home:depth:messages:)`` and
/// ``delete(_:etag:home:depth:messages:)``, touch a single resource inside the caller's own home
/// and are always conditional.
///
/// Credentials go only where the endpoints' host rule allows, which is `*.icloud.com` over HTTPS.
/// The transport never follows a redirect: each hop comes back here and is checked before the
/// next request is sent. Every error is an ``ICloudError`` with our own words, never the server's.
public actor DAVClient {
    public nonisolated let service: DAVService
    private let credentials: AppleCredentials
    private let endpoints: ICloudEndpoints
    private let transport: any DAVTransport
    private let timeout: Duration
    private let userAgent: String
    private var principal: URL?
    private var homeURL: URL?

    static let maxRedirects = 5

    public init(
        service: DAVService,
        credentials: AppleCredentials,
        endpoints: ICloudEndpoints = .production,
        transport: any DAVTransport,
        timeout: Duration = .seconds(30),
        userAgent: String = "icloud-mcp"
    ) {
        self.service = service
        self.credentials = credentials
        self.endpoints = endpoints
        self.transport = transport
        self.timeout = timeout
        self.userAgent = userAgent
    }

    /// Where discovery starts, such as `https://caldav.icloud.com/`.
    public nonisolated var startURL: URL { service.start(in: endpoints) }

    // MARK: Discovery

    /// The signed-in user's principal URL (RFC 5397 `current-user-principal`). Asked for once.
    public func principalURL() async throws(ICloudError) -> URL {
        if let principal { return principal }
        let root = try await propfind(
            startURL,
            depth: .resource,
            body:
                "<d:propfind \(service.namespaces)><d:prop><d:current-user-principal/></d:prop></d:propfind>"
        )
        guard let href = root.responses.first?.property("current-user-principal")?.firstHref,
            let url = DAVURL.resolve(href, against: root.url)
        else { throw .unavailable(.init(code: "NO_PRINCIPAL")) }
        principal = url
        return url
    }

    /// The user's calendar or address book home, found through the principal. Asked for once.
    public func home() async throws(ICloudError) -> URL {
        if let homeURL { return homeURL }
        let answer = try await propfind(
            try await principalURL(),
            depth: .resource,
            body: "<d:propfind \(service.namespaces)><d:prop><s:\(service.homeSet)/></d:prop></d:propfind>"
        )
        guard let href = answer.responses.first?.property(service.homeSet)?.firstHref,
            let url = DAVURL.resolve(href, against: answer.url)
        else { throw .unavailable(.init(code: "NO_HOME")) }
        let home = DAVURL.collection(url)
        homeURL = home
        return home
    }

    // MARK: Reads

    public func propfind(_ url: URL, depth: DAVDepth, body: String) async throws(ICloudError)
        -> DAVMultistatus
    {
        try await multistatus("PROPFIND", url, depth: depth, body: body)
    }

    public func report(
        _ url: URL,
        depth: DAVDepth = .members,
        body: String
    ) async throws(ICloudError) -> DAVMultistatus {
        try await multistatus("REPORT", url, depth: depth, body: body)
    }

    /// Several resources of one collection in a single multiget report. Callers with many resources
    /// send them in batches.
    public func multiget(in collection: URL, urls: [URL]) async throws(ICloudError) -> [DAVResource] {
        if urls.isEmpty { return [] }
        let hrefs = urls.map { "<d:href>\(davEscapeXML(DAVURL.path(of: $0)))</d:href>" }
            .joined(separator: "\n  ")
        let body = """
            <s:\(service.multiget) \(service.namespaces)>
              <d:prop><d:getetag/><s:\(service.dataProperty)/></d:prop>
              \(hrefs)
            </s:\(service.multiget)>
            """
        return resources(in: try await report(collection, body: body))
    }

    /// One resource, or nil when it does not exist.
    public func resource(at url: URL) async throws(ICloudError) -> DAVResource? {
        guard let parent = DAVURL.parent(of: url) else { return nil }
        return try await multiget(in: parent, urls: [url]).first
    }

    /// The resources a report returned: every response that carries this service's data property.
    public nonisolated func resources(in answer: DAVMultistatus) -> [DAVResource] {
        answer.responses.compactMap { response in
            guard let data = response.text(service.dataProperty), !data.isEmpty,
                let url = answer.url(of: response)
            else { return nil }
            return DAVResource(url: url, etag: response.text("getetag"), data: data)
        }
    }

    /// Members of a collection added, changed or removed since `token` (RFC 6578).
    public func syncCollection(_ collection: URL, token: String) async throws(ICloudError) -> DAVSyncResult {
        let body = """
            <d:sync-collection \(service.namespaces)>
              <d:sync-token>\(davEscapeXML(token))</d:sync-token>
              <d:sync-level>1</d:sync-level>
              <d:prop><d:getetag/></d:prop>
            </d:sync-collection>
            """
        let answer: DAVMultistatus
        do {
            answer = try await report(collection, body: body)
        } catch .unavailable(let upstream) where upstream.status == 403 || upstream.status == 409 {
            // RFC 6578 3.2: an invalid or expired token is a 403 or 409 (DAV:valid-sync-token).
            return .expired
        }
        guard let token = answer.syncToken else { throw .unavailable(.init(code: "NO_SYNC_TOKEN")) }
        var changed: [URL] = []
        var removed: [URL] = []
        let own = DAVURL.normalise(collection).absoluteString
        for response in answer.responses {
            guard let url = answer.url(of: response), url.absoluteString != own else { continue }
            if response.status == 404 { removed.append(url) } else { changed.append(url) }
        }
        return .changes(token: token, changed: changed, removed: removed)
    }

    /// Downloads a file with GET, for a managed attachment (RFC 8607) of one of the user's own
    /// events. The URL is held to the same rule as every request. A redirect to Apple's content host
    /// (`*.icloud-content.com`) is followed without credentials, and none are sent after it.
    public func download(_ url: URL, maxBytes: Int) async throws(ICloudError) -> DAVDownload {
        let (_, response) = try await exchange(
            Exchange(
                method: "GET", url: url, headers: ["Accept": "*/*"], ok: [200], contentHost: true,
                bodyLimit: maxBytes)
        )
        return DAVDownload(data: response.body, contentType: response.headers["content-type"])
    }

    // MARK: Writes

    /// Writes one resource: creates it, never replacing an existing one, or replaces the version
    /// that was read. Returns the new ETag when iCloud sends one. Redirects are refused, so the
    /// write only ever goes to `url`.
    @discardableResult
    public func put(
        _ url: URL,
        body: String,
        precondition: DAVPrecondition,
        depth: Int? = nil,
        messages: DAVWriteMessages
    ) async throws(ICloudError) -> String? {
        try DAVURL.requireResource(url, inside: try await home(), depth: depth, refusal: messages.outsideHome)
        var headers = ["Content-Type": service.contentType]
        switch precondition {
        case .create: headers["If-None-Match"] = "*"
        case .etag(let etag): headers["If-Match"] = etag
        }
        let (_, response) = try await exchange(
            Exchange(
                method: "PUT",
                url: url,
                headers: headers,
                body: Data(body.utf8),
                ok: [200, 201, 204],
                write: messages,
                preconditionFailed: precondition == .create ? messages.exists : messages.changed
            ))
        return response.headers["etag"]
    }

    /// Deletes one resource, only if it is still the version that was read.
    public func delete(
        _ url: URL,
        etag: String,
        depth: Int? = nil,
        messages: DAVWriteMessages
    ) async throws(ICloudError) {
        try DAVURL.requireResource(url, inside: try await home(), depth: depth, refusal: messages.outsideHome)
        _ = try await exchange(
            Exchange(
                method: "DELETE",
                url: url,
                headers: ["If-Match": etag],
                ok: [200, 204],
                write: messages,
                preconditionFailed: messages.changed
            ))
    }

    // MARK: The one place requests are sent

    private struct Exchange {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?
        var ok: Set<Int>
        /// Set for a PUT or DELETE. Redirects are then refused, not followed: only the first URL was
        /// checked against the home, and a hop could point the write at another resource.
        var write: DAVWriteMessages?
        var preconditionFailed: String?
        /// A GET that may be redirected to Apple's content host, which then gets no credentials.
        var contentHost = false
        var bodyLimit = DAVRequest.defaultBodyLimit
    }

    private func multistatus(
        _ method: String,
        _ url: URL,
        depth: DAVDepth,
        body: String
    ) async throws(ICloudError) -> DAVMultistatus {
        let (final, response) = try await exchange(
            Exchange(
                method: method,
                url: url,
                headers: [
                    "Depth": depth.rawValue,
                    "Content-Type": "application/xml; charset=utf-8",
                    "Accept": "application/xml, text/xml",
                ],
                body: Data(body.utf8),
                ok: [200, 207]
            ))
        guard let answer = DAVMultistatus.parse(response.body, from: final) else {
            throw .unavailable(.init(status: response.status, code: "BAD_RESPONSE"))
        }
        return answer
    }

    /// Sends one request, following redirects by hand. Returns an answer whose status is expected.
    private func exchange(_ exchange: Exchange) async throws(ICloudError) -> (URL, DAVResponse) {
        var target = DAVURL.normalise(exchange.url)
        var credentialed = true
        for hop in 0...Self.maxRedirects {
            // After a hop to Apple's content host, credentials are never sent again.
            if credentialed && !(exchange.contentHost && hop > 0 && Self.isContentURL(target)) {
                try endpoints.hostRule.requireCredentialed(target)
            } else {
                credentialed = false
                guard Self.isContentURL(target) else {
                    throw .refused("Refusing to follow a redirect away from iCloud")
                }
            }
            var headers = exchange.headers
            headers["User-Agent"] = userAgent
            if credentialed { headers["Authorization"] = authorization() }
            let request = DAVRequest(
                method: exchange.method,
                url: target,
                headers: headers,
                body: exchange.body,
                bodyLimit: exchange.bodyLimit,
                readsBody: exchange.write == nil
            )

            let response: DAVResponse
            do {
                response = try await transport.send(request, timeout: timeout)
            } catch {
                throw failure(error, exchange)
            }

            switch response.status {
            case 300..<400:
                if exchange.write != nil {
                    throw .unavailable(.init(status: response.status, code: "WRITE_REDIRECTED"))
                }
                guard let location = response.headers["location"],
                    let next = DAVURL.resolve(location, against: target)
                else { throw .unavailable(.init(status: response.status, code: "BAD_REDIRECT")) }
                target = next
            case 401:
                throw .authenticationRejected
            case 404:
                throw .notFound("Not found in \(service.name)")
            case 412:
                throw .changedSincePreview(
                    exchange.preconditionFailed ?? "It changed in iCloud, so nothing was written.")
            case let status where exchange.ok.contains(status):
                return (target, response)
            case let status:
                if let write = exchange.write, status >= 500 {
                    throw .unconfirmedWrite(unconfirmed("\(service.name) returned HTTP \(status)", write))
                }
                throw .unavailable(.init(status: status))
            }
        }
        throw .unavailable(.init(code: "TOO_MANY_REDIRECTS"))
    }

    private func failure(_ error: any Error, _ exchange: Exchange) -> ICloudError {
        let transportError = error as? DAVTransportError ?? .failed
        if case .bodyTooLarge(let declared) = transportError {
            let size = declared.map { "at least \(Self.formatBytes($0))" } ?? "too large"
            return .limitExceeded(
                "The attachment is \(size), over the \(Self.formatBytes(exchange.bodyLimit)) limit, "
                    + "so it was not downloaded.")
        }
        let timedOut = transportError == .timedOut
        if let write = exchange.write {
            return .unconfirmedWrite(
                unconfirmed("Request to \(service.name) \(timedOut ? "timed out" : "failed")", write))
        }
        return .unavailable(.init(code: timedOut ? "ETIMEDOUT" : "REQUEST_FAILED"))
    }

    private func unconfirmed(_ what: String, _ messages: DAVWriteMessages) -> String {
        "\(what); the change may or may not have been saved. \(messages.checkHint)"
    }

    private static func isContentURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
            let host = url.host(percentEncoded: false)
        else { return false }
        return HostRule.isICloudContentHost(host)
    }

    /// The password is read here and nowhere else in the DAV code.
    private func authorization() -> String {
        "Basic " + Data("\(credentials.appleID):\(credentials.appPassword)".utf8).base64EncodedString()
    }

    /// `512 B`, `1.5 KB`, `10.0 MB`: the same as the TypeScript server's messages.
    public static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let value = bytes < 1024 * 1024 ? Double(bytes) / 1024 : Double(bytes) / (1024 * 1024)
        let tenths = Int((value * 10).rounded())
        return "\(tenths / 10).\(tenths % 10) \(bytes < 1024 * 1024 ? "KB" : "MB")"
    }
}
