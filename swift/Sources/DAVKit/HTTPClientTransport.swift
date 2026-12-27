import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1

/// The real transport: HTTPS through AsyncHTTPClient, with redirects switched off.
///
/// Make one for the life of the server and call ``shutdown()`` when it stops. It holds no
/// credentials and knows nothing about iCloud; the client above it decides where each request goes.
public final class HTTPClientTransport: DAVTransport {
    private let client: HTTPClient

    public init() {
        var configuration = HTTPClient.Configuration()
        // A redirect must come back to the DAV client, which checks the host before the next hop.
        configuration.redirectConfiguration = .disallow
        client = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
    }

    public func shutdown() async throws {
        try await client.shutdown()
    }

    public func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse {
        var outgoing = HTTPClientRequest(url: request.url.absoluteString)
        outgoing.method = HTTPMethod(rawValue: request.method)
        for (name, value) in request.headers { outgoing.headers.replaceOrAdd(name: name, value: value) }
        if let body = request.body { outgoing.body = .bytes(ByteBuffer(bytes: body)) }

        let seconds = timeout.components.seconds
        let nanoseconds = timeout.components.attoseconds / 1_000_000_000
        let deadline = NIODeadline.now() + .seconds(seconds) + .nanoseconds(nanoseconds)
        do {
            let response = try await client.execute(outgoing, deadline: deadline)
            var headers: [String: String] = [:]
            for header in response.headers { headers[header.name.lowercased()] = header.value }
            let status = Int(response.status.code)
            guard request.readsBody else { return DAVResponse(status: status, headers: headers) }

            let declared = headers["content-length"].flatMap { Int($0) }
            if let declared, declared > request.bodyLimit {
                throw DAVTransportError.bodyTooLarge(declared: declared)
            }
            do {
                let buffer = try await response.body.collect(upTo: request.bodyLimit)
                let body = Data(buffer.readableBytesView)
                return DAVResponse(status: status, headers: headers, body: body)
            } catch is NIOTooManyBytesError {
                throw DAVTransportError.bodyTooLarge(declared: declared)
            }
        } catch let error as DAVTransportError {
            throw error
        } catch let error as HTTPClientError
            where error == .deadlineExceeded || error == .connectTimeout || error == .readTimeout
        {
            throw DAVTransportError.timedOut
        } catch {
            // The error's own text can quote the URL, so it goes no further.
            throw DAVTransportError.failed
        }
    }
}
