public import Foundation

/// Where iCloud is. Release builds can only reach the real services.
public struct ICloudEndpoints: Sendable {
    /// Where CalDAV discovery starts.
    public let calDAV: URL
    /// Where CardDAV discovery starts.
    public let cardDAV: URL
    /// The IMAP server, reached over implicit TLS.
    public let imapHost: String
    public let imapPort: Int
    /// The rule every credentialed DAV request and redirect hop is checked against.
    public let hostRule: HostRule

    /// The real iCloud services.
    public static let production = ICloudEndpoints(
        calDAV: url("https://caldav.icloud.com/"),
        cardDAV: url("https://contacts.icloud.com/"),
        imapHost: "imap.mail.me.com",
        imapPort: 993,
        hostRule: .iCloud
    )

    private init(calDAV: URL, cardDAV: URL, imapHost: String, imapPort: Int, hostRule: HostRule) {
        self.calDAV = calDAV
        self.cardDAV = cardDAV
        self.imapHost = imapHost
        self.imapPort = imapPort
        self.hostRule = hostRule
    }

    private static func url(_ string: StaticString) -> URL {
        guard let url = URL(string: "\(string)") else { preconditionFailure("Invalid endpoint literal") }
        return url
    }
}

#if DEBUG
    extension ICloudEndpoints {
        /// Endpoints for tests: one fake DAV server for calendar and contacts, and a test IMAP server.
        /// Not compiled into release builds, so a deployed server cannot be pointed anywhere else.
        public static func testing(dav: URL, imapHost: String = "127.0.0.1", imapPort: Int = 993) -> Self {
            ICloudEndpoints(
                calDAV: dav,
                cardDAV: dav,
                imapHost: imapHost,
                imapPort: imapPort,
                hostRule: .testServer(dav)
            )
        }
    }
#endif
