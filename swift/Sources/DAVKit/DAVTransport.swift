public import Foundation

/// One HTTP request to a DAV server, as plain values.
public struct DAVRequest: Sendable, Equatable {
    /// `PROPFIND`, `REPORT`, `GET`, `PUT` or `DELETE`.
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    /// The most body bytes to read. A longer answer fails with ``DAVTransportError/bodyTooLarge``,
    /// without reading the rest.
    public var bodyLimit: Int
    /// False for a write: the status alone says whether it was saved, so a body that stalls or
    /// breaks must not turn a saved change into an error. The answer then has an empty body.
    public var readsBody: Bool

    public init(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        bodyLimit: Int = DAVRequest.defaultBodyLimit,
        readsBody: Bool = true
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.bodyLimit = bodyLimit
        self.readsBody = readsBody
    }

    /// Enough for an address book of contacts with photos, 100 to a request.
    public static let defaultBodyLimit = 128 * 1024 * 1024
}

/// The answer to a ``DAVRequest``. Redirects are not followed: a 3xx comes back as it is.
public struct DAVResponse: Sendable, Equatable {
    public var status: Int
    /// Header names are lower case.
    public var headers: [String: String]
    public var body: Data

    public init(
        status: Int,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Why a transport could not give an answer. Anything else it throws counts as ``failed``.
public enum DAVTransportError: Error, Sendable, Equatable {
    case timedOut
    case failed
    /// The body is longer than the request's ``DAVRequest/bodyLimit``. Holds the declared length
    /// when the server sent one.
    case bodyTooLarge(declared: Int?)
}

/// Sends one HTTP request and never follows a redirect.
///
/// This is the seam tests replace with a fake iCloud. The DAV client above it adds the
/// credentials, checks every URL and redirect hop against the host rule, and follows redirects by
/// hand, so a transport never decides where credentials go.
public protocol DAVTransport: Sendable {
    func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse
}

/// One resource in a collection, such as an `.ics` or `.vcf` file.
public struct DAVResource: Sendable, Equatable {
    public var url: URL
    public var etag: String?
    public var data: String

    public init(
        url: URL,
        etag: String? = nil,
        data: String
    ) {
        self.url = url
        self.etag = etag
        self.data = data
    }
}

/// The condition a write is sent with, so it never overwrites something it did not read.
public enum DAVPrecondition: Sendable, Equatable {
    /// Create only: `If-None-Match: *`, so an existing resource is never replaced.
    case create
    /// Replace or delete only the version that was read: `If-Match` with its ETag.
    case etag(String)
}
