import DAVKit
public import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// A subscribed calendar's feed could not be fetched or used. The message is safe to show: it never
/// holds the feed's address, which carries a secret token.
public struct CalendarFeedError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    static let notPublic = CalendarFeedError(
        "The subscribed calendar’s address is not on the public internet")
    static let tooLarge = CalendarFeedError("The subscribed calendar’s feed is too large")
    static let timedOut = CalendarFeedError("The subscribed calendar’s feed timed out")
    static let failed = CalendarFeedError("Could not fetch the subscribed calendar’s feed")
}

/// The bounds on one feed request.
public struct FeedLimits: Sendable, Equatable {
    /// For the whole request, from connecting to the last byte.
    public var timeout: Duration
    public var maxBytes: Int

    public init(timeout: Duration = .seconds(20), maxBytes: Int = 20 * 1024 * 1024) {
        self.timeout = timeout
        self.maxBytes = maxBytes
    }
}

/// What one feed request came back with. The body is only read for a 200.
public struct FeedResponse: Sendable, Equatable {
    public var status: Int
    public var location: String?
    public var body: String

    public init(status: Int, location: String? = nil, body: String = "") {
        self.status = status
        self.location = location
        self.body = body
    }
}

/// One HTTPS GET of a feed, with no redirects followed and no credentials. Tests pass a fake.
///
/// An implementation must refuse an address that is not on the public internet when it connects,
/// so a host name that resolves somewhere private gets nothing.
public protocol FeedTransport: Sendable {
    func get(_ url: URL, limits: FeedLimits) async throws(CalendarFeedError) -> FeedResponse
}

/// Fetches the iCalendar feed behind a subscribed calendar (webcal, such as a Google Calendar
/// "secret address in iCal format").
///
/// The fetch never sends the caller's Apple credentials, only goes over HTTPS, follows a few
/// redirects by hand so each hop is checked again, and is bounded in size and time. The address
/// comes from iCloud, never from a caller, and stays out of results, errors and logs.
struct FeedFetcher: Sendable {
    static let maxRedirects = 5

    var transport: any FeedTransport
    var limits = FeedLimits()

    func fetch(_ feed: FeedURL) async throws(CalendarFeedError) -> String {
        var target = Self.normalise(feed.href)
        for _ in 0...Self.maxRedirects {
            guard let url = target else {
                throw CalendarFeedError("The subscribed calendar’s address is not a usable https URL")
            }
            let result = try await transport.get(url, limits: limits)
            if (300..<400).contains(result.status) {
                guard let location = result.location, !location.isEmpty else {
                    throw CalendarFeedError("The subscribed calendar’s feed redirected nowhere")
                }
                guard let next = DAVURL.resolve(location, against: url) else {
                    throw CalendarFeedError("The subscribed calendar’s feed redirected to an invalid address")
                }
                target = Self.normalise(next.absoluteString)
                continue
            }
            guard result.status == 200 else {
                throw CalendarFeedError("The subscribed calendar’s feed returned HTTP \(result.status)")
            }
            guard
                String(result.body.prefix(4096)).range(of: "BEGIN:VCALENDAR", options: .caseInsensitive)
                    != nil
            else {
                throw CalendarFeedError("The subscribed calendar’s feed is not iCalendar data")
            }
            return result.body
        }
        throw CalendarFeedError("Too many redirects from the subscribed calendar’s feed")
    }

    /// `webcal://`, `webcals://` and `http://` become `https://`; anything else but `https://` is
    /// refused. Nil for an unusable address.
    static func normalise(_ raw: String) -> URL? {
        let trimmed = Values.trim(raw)
        guard var parts = URLComponents(string: trimmed), let scheme = parts.scheme?.lowercased() else {
            return nil
        }
        if ["webcal", "webcals", "http"].contains(scheme) { parts.scheme = "https" }
        guard parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty else { return nil }
        parts.scheme = "https"
        return parts.url
    }
}

/// Which IP addresses are on the public internet.
enum PublicAddress {
    /// An IPv4 or IPv6 address as its bytes, or nil when the text is not one.
    static func bytes(_ address: String) -> [UInt8]? {
        var four = in_addr()
        if inet_pton(AF_INET, address, &four) == 1 {
            return withUnsafeBytes(of: &four) { Array($0) }
        }
        var six = in6_addr()
        if inet_pton(AF_INET6, address, &six) == 1 {
            return withUnsafeBytes(of: &six) { Array($0) }
        }
        return nil
    }

    private static let blockedV4: [(String, Int)] = [
        ("0.0.0.0", 8), ("10.0.0.0", 8), ("100.64.0.0", 10), ("127.0.0.0", 8), ("169.254.0.0", 16),
        ("172.16.0.0", 12), ("192.0.0.0", 24), ("192.0.2.0", 24), ("192.88.99.0", 24),
        ("192.168.0.0", 16), ("198.18.0.0", 15), ("198.51.100.0", 24), ("203.0.113.0", 24),
        ("224.0.0.0", 4), ("240.0.0.0", 4),
    ]

    private static let blockedV6: [(String, Int)] = [
        ("::", 128), ("::1", 128), ("64:ff9b::", 96), ("64:ff9b:1::", 48), ("100::", 64),
        ("2001::", 23), ("2001:db8::", 32), ("2002::", 16), ("fc00::", 7), ("fe80::", 10),
        ("fec0::", 10), ("ff00::", 8),
    ]

    private static func inside(_ address: [UInt8], _ network: String, _ prefix: Int) -> Bool {
        guard let base = bytes(network), base.count == address.count else { return false }
        for index in 0..<address.count {
            let bits = min(8, prefix - index * 8)
            if bits <= 0 { break }
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
            if address[index] & mask != base[index] & mask { return false }
        }
        return true
    }

    /// Whether the address is on the public internet: not private, loopback, link-local, reserved
    /// or multicast. An IPv4 address written as IPv6 (`::ffff:a.b.c.d`) is held to the IPv4 rules.
    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            return !blockedV4.contains { inside(bytes, $0.0, $0.1) }
        }
        guard bytes.count == 16 else { return false }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isPublic(Array(bytes[12...]))
        }
        return !blockedV6.contains { inside(bytes, $0.0, $0.1) }
    }

    static func isPublic(_ address: String) -> Bool {
        bytes(address).map { isPublic($0) } ?? false
    }

    /// The address as text, for connecting to exactly it.
    static func text(_ bytes: [UInt8]) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        let family = bytes.count == 4 ? AF_INET : AF_INET6
        let written = bytes.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &buffer, 64) }
        guard written != nil else { return nil }
        let end = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Every address a host name resolves to. Blocks while the system resolver works.
    static func resolve(_ host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
            hints.ai_socktype = SOCK_STREAM
        #else
            hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var found: [[UInt8]] = []
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let entry = next {
            if let address = entry.pointee.ai_addr {
                if entry.pointee.ai_family == AF_INET {
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                        var value = pointer.pointee.sin_addr
                        found.append(withUnsafeBytes(of: &value) { Array($0) })
                    }
                } else if entry.pointee.ai_family == AF_INET6 {
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                        var value = pointer.pointee.sin6_addr
                        found.append(withUnsafeBytes(of: &value) { Array($0) })
                    }
                }
            }
            next = entry.pointee.ai_next
        }
        return found
    }
}
