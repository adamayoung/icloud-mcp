public import Foundation

/// Decides where credentials may be sent: only to `*.icloud.com` over HTTPS.
///
/// Every credentialed request and every redirect hop is checked against a rule, so no URL or id
/// from a caller or from a server's answer can choose the host.
public struct HostRule: Sendable {
    private let testOrigin: Origin?

    /// The production rule. Release builds have no other.
    public static let iCloud = HostRule(testOrigin: nil)

    private init(testOrigin: Origin?) {
        self.testOrigin = testOrigin
    }

    /// Whether credentials may be sent to `url`.
    public func allowsCredentials(to url: URL) -> Bool {
        if let testOrigin { return Origin(url) == testOrigin }
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            let host = url.host(percentEncoded: false)
        else { return false }
        return Self.isICloudHost(host)
    }

    /// Throws unless credentials may be sent to `url`.
    public func requireCredentialed(_ url: URL) throws(ICloudError) {
        guard allowsCredentials(to: url) else {
            throw .refused("Refusing to send credentials to a host that is not iCloud")
        }
    }

    /// `icloud.com` or any name under it.
    public static func isICloudHost(_ host: String) -> Bool {
        isHost(host, under: "icloud.com")
    }

    /// Apple's content host, `*.icloud-content.com`. A managed attachment download may be redirected
    /// there; that hop is followed without credentials.
    public static func isICloudContentHost(_ host: String) -> Bool {
        isHost(host, under: "icloud-content.com")
    }

    private static func isHost(_ host: String, under domain: String) -> Bool {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.suffix(2).joined(separator: ".") == domain else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty
                && label.utf8.allSatisfy { byte in
                    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
                }
        }
    }

    private struct Origin: Sendable, Equatable {
        var scheme: String?
        var host: String?
        var port: Int?

        init(_ url: URL) {
            scheme = url.scheme?.lowercased()
            host = url.host(percentEncoded: false)?.lowercased()
            port = url.port
        }
    }
}

#if DEBUG
    extension HostRule {
        /// A rule for tests that allows exactly one origin (scheme, host and port), such as a fake
        /// DAV server on the loopback address. Not compiled into release builds.
        public static func testServer(_ base: URL) -> HostRule {
            HostRule(testOrigin: Origin(base))
        }
    }
#endif
