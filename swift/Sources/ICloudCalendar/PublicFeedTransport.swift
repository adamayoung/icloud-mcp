import AsyncHTTPClient
public import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// The real feed transport: one HTTPS GET to an address on the public internet.
///
/// The host name is resolved here, every address it resolves to must be public, and the connection
/// is then made to one of exactly those addresses, so a name that later resolves somewhere private
/// (DNS rebinding) can't slip past. TLS still checks the certificate against the host name. No
/// credentials or cookies are sent, and redirects come back to the caller.
public struct PublicFeedTransport: FeedTransport {
    private let userAgent: String

    public init(userAgent: String = "icloud-mcp") {
        self.userAgent = userAgent
    }

    public func get(_ url: URL, limits: FeedLimits) async throws(CalendarFeedError) -> FeedResponse {
        guard url.scheme?.lowercased() == "https", var host = url.host(percentEncoded: false), !host.isEmpty
        else { throw .failed }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }

        var configuration = HTTPClient.Configuration()
        configuration.redirectConfiguration = .disallow
        if let literal = PublicAddress.bytes(host) {
            guard PublicAddress.isPublic(literal) else { throw .notPublic }
        } else {
            let name = host
            let resolved =
                (try? await NIOThreadPool.singleton.runIfActive { PublicAddress.resolve(name) }) ?? []
            guard !resolved.isEmpty else {
                throw CalendarFeedError("\(CalendarFeedError.failed.message) (ENOTFOUND)")
            }
            guard resolved.allSatisfy(PublicAddress.isPublic), let address = PublicAddress.text(resolved[0])
            else { throw .notPublic }
            // Connect to the address that was checked, not to whatever the name resolves to next.
            for name in Self.pinnedNames(for: url, host: host) { configuration.dnsOverride[name] = address }
        }

        let client = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
        let result: Result<FeedResponse, CalendarFeedError>
        do {
            result = .success(try await send(url, with: client, limits: limits))
        } catch let error as CalendarFeedError {
            result = .failure(error)
        } catch let error as HTTPClientError
            where error == .deadlineExceeded || error == .connectTimeout || error == .readTimeout
        {
            result = .failure(.timedOut)
        } catch {
            // The error's own text can quote the address, so it goes no further.
            result = .failure(.failed)
        }
        try? await client.shutdown()
        return try result.get()
    }

    /// Every spelling of the host the address is pinned under.
    ///
    /// The client looks a pin up by the host exactly as it reads it from the URL, and a pin it
    /// doesn't find means it resolves the name again by itself. So the pin is filed under the
    /// client's reading as well as ours, and in lower case, and a name written in capitals or
    /// with escapes can't go unpinned.
    static func pinnedNames(for url: URL, host: String) -> Set<String> {
        var names: Set = [host, host.lowercased()]
        for reading in [url.host(percentEncoded: true), URL(string: url.absoluteString)?.host] {
            guard var name = reading, !name.isEmpty else { continue }
            if name.hasPrefix("[") && name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
            names.insert(name)
            names.insert(name.lowercased())
        }
        return names
    }

    private func send(_ url: URL, with client: HTTPClient, limits: FeedLimits) async throws -> FeedResponse {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = .GET
        request.headers.add(name: "Accept", value: "text/calendar, */*;q=0.5")
        request.headers.add(name: "User-Agent", value: userAgent)

        let seconds = limits.timeout.components.seconds
        let nanoseconds = limits.timeout.components.attoseconds / 1_000_000_000
        let deadline = NIODeadline.now() + .seconds(seconds) + .nanoseconds(nanoseconds)
        let response = try await client.execute(request, deadline: deadline)
        let status = Int(response.status.code)
        if (300..<400).contains(status) {
            return FeedResponse(status: status, location: response.headers.first(name: "location"))
        }
        guard status == 200 else { return FeedResponse(status: status) }
        if let declared = response.headers.first(name: "content-length").flatMap({ Int($0) }),
            declared > limits.maxBytes
        {
            throw CalendarFeedError.tooLarge
        }
        do {
            let buffer = try await response.body.collect(upTo: limits.maxBytes)
            return FeedResponse(
                status: status, body: String(decoding: buffer.readableBytesView, as: UTF8.self))
        } catch is NIOTooManyBytesError {
            throw CalendarFeedError.tooLarge
        }
    }
}
