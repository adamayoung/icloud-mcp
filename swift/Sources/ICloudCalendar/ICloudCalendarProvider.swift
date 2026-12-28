public import DAVKit
public import Foundation
public import ICloudCore

/// The real calendars: iCloud over CalDAV. Make one for the life of the server; it holds no
/// credentials, and each reader or writer it makes is for one tool call.
public struct ICloudCalendarProvider: CalendarProviding {
    private let endpoints: ICloudEndpoints
    private let transport: any DAVTransport
    private let feeds: any FeedTransport
    private let userAgent: String
    private let productID: String
    private let clock: @Sendable () -> Date
    private let newUID: @Sendable () -> String
    private let advice: CalendarAdvice

    /// - Parameters:
    ///   - transport: Carries the CalDAV requests, which hold the caller's credentials.
    ///   - feeds: Fetches subscribed calendars' feeds, without credentials. Nil means the real one.
    ///   - productID: PRODID of the events this creates, such as `-//icloud-mcp//1.0.0//EN`.
    ///   - clock: The time a write is stamped with. Tests pass a fixed one.
    ///   - newUID: The UID of a new event. Tests pass a fixed one.
    ///   - advice: What error messages tell the caller to do next.
    public init(
        endpoints: ICloudEndpoints = .production,
        transport: any DAVTransport,
        feeds: (any FeedTransport)? = nil,
        userAgent: String = "icloud-mcp",
        productID: String = "-//icloud-mcp//EN",
        clock: @escaping @Sendable () -> Date = { Date() },
        newUID: @escaping @Sendable () -> String = { UUID().uuidString.uppercased() },
        advice: CalendarAdvice = .plain
    ) {
        self.advice = advice
        self.productID = productID
        self.clock = clock
        self.newUID = newUID
        self.endpoints = endpoints
        self.transport = transport
        self.feeds = feeds ?? PublicFeedTransport(userAgent: userAgent)
        self.userAgent = userAgent
    }

    public func reader(for credentials: AppleCredentials) -> any CalendarReading {
        client(for: credentials)
    }

    public func writer(for credentials: AppleCredentials) -> any CalendarWriting {
        client(for: credentials)
    }

    private func client(for credentials: AppleCredentials) -> CalDAVCalendar {
        CalDAVCalendar(
            dav: DAVClient(
                service: .calendar,
                credentials: credentials,
                endpoints: endpoints,
                transport: transport,
                userAgent: userAgent
            ),
            feeds: FeedFetcher(transport: feeds),
            productID: productID,
            clock: clock,
            newUID: newUID,
            advice: advice
        )
    }
}
