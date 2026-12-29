public import DAVKit
import Foundation
public import ICloudCore
import Synchronization

/// A fake iCloud at the transport seam: it records every request and answers from routes.
///
/// A route returns an answer or nil to pass the request on. Requests no route takes get 404.
public final class FakeICloud: DAVTransport {
    public typealias Route = @Sendable (DAVRequest) -> DAVResponse?

    private let routes: [Route]
    private let log = Mutex<[DAVRequest]>([])

    public init(routes: [Route] = []) {
        self.routes = routes
    }

    /// Every request sent so far, in order.
    public var requests: [DAVRequest] { log.withLock { $0 } }

    public func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse {
        log.withLock { $0.append(request) }
        for route in routes {
            guard let response = route(request) else { continue }
            // As the real transport does: an answer over the request's limit is never handed over.
            let declared = response.headers["content-length"].flatMap { Int($0) }
            if request.readsBody, max(declared ?? 0, response.body.count) > request.bodyLimit {
                throw DAVTransportError.bodyTooLarge(declared: declared)
            }
            return response
        }
        return DAVResponse(status: 404, body: Data("not found".utf8))
    }
}

extension FakeICloud {
    /// Credentials no real account has, for asserting they never show up in results or logs.
    public static let appleID = "me@icloud.com"
    public static let appPassword = "abcd-efgh-ijkl-mnop"

    public static func credentials() throws -> AppleCredentials {
        try AppleCredentials(appleID: appleID, appPassword: appPassword)
    }

    /// The `Authorization` header a request with ``credentials()`` carries.
    public static var authorization: String {
        "Basic " + Data("\(appleID):\(appPassword)".utf8).base64EncodedString()
    }

    /// A `207 Multi-Status` answer.
    public static func xml(_ body: String, status: Int = 207) -> DAVResponse {
        DAVResponse(status: status, headers: ["content-type": "application/xml"], body: Data(body.utf8))
    }

    /// A multistatus document around `inner`, with DAV as the default namespace, `cal` for CalDAV
    /// and `card` for CardDAV.
    public static func multistatus(_ inner: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <multistatus xmlns="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav" \
        xmlns:card="urn:ietf:params:xml:ns:carddav">\(inner)</multistatus>
        """
    }

    /// A propstat that says its properties were found.
    public static func ok(_ properties: String) -> String {
        "<propstat><prop>\(properties)</prop><status>HTTP/1.1 200 OK</status></propstat>"
    }

    /// Answers a method on one exact URL.
    public static func route(_ method: String, _ url: String, _ response: DAVResponse) -> Route {
        { request in
            request.method == method && request.url.absoluteString == url ? response : nil
        }
    }

    /// Text of a request body.
    public static func body(_ request: DAVRequest) -> String {
        String(decoding: request.body ?? Data(), as: UTF8.self)
    }
}
