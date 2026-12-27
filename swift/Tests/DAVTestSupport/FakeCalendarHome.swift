public import DAVKit
import Foundation
import Synchronization

/// A fake iCloud calendar home with the addresses and answers the TypeScript tests use: `home`
/// (writable), `ABC-DEF` (read-only, named "Shared & Work"), a reminders list and the inbox.
///
/// Events are kept by `<calendar>/<resource>.ics`. A REPORT gets every event of the calendar (a
/// calendar-query) or the ones it asks for (a multiget). PUT and DELETE honour If-Match and
/// If-None-Match as iCloud does.
public final class FakeCalendarHome: Sendable {
    public static let root = "https://caldav.icloud.com/"
    public static let principal = "https://caldav.icloud.com/123456/principal/"
    public static let home = "https://p42-caldav.icloud.com/123456/calendars/"
    /// The secret feed address of the subscribed calendar.
    public static let feedAddress =
        "webcal://calendar.example.com/ical/work%40example.com/private-s3cr3t/basic.ics"

    public struct Event: Sendable, Equatable {
        public var data: String
        public var etag: String? = "\"etag-1\""

        public init(data: String, etag: String? = "\"etag-1\"") {
            self.data = data
            self.etag = etag
        }
    }

    /// The subscribed calendar `sub-1234` ("Google Work") to list beside the others.
    public enum Subscription: Sendable {
        case none
        /// With the feed address iCloud gives, or without one.
        case listed(feed: String?)
    }

    public let iCloud: FakeICloud
    private let state: State

    /// - Parameters:
    ///   - events: By `<calendar>/<resource>.ics`.
    ///   - owner: The answer to a question about the principal's name and addresses.
    ///   - routes: Answer before the home does.
    public init(
        _ events: [String: String] = [:],
        subscription: Subscription = .none,
        syncTokens: [String: String] = ["home": "home-token-1", "ABC-DEF": "work-token-1"],
        owner: String? = nil,
        routes: [FakeICloud.Route] = []
    ) {
        let state = State(events.mapValues { Event(data: $0) })
        self.state = state
        let calendars = Self.calendarsAnswer(subscription, syncTokens)
        iCloud = FakeICloud(
            routes: routes + [
                FakeICloud.route("PROPFIND", Self.root, FakeICloud.xml(Self.principalAnswer)),
                { request in
                    guard request.method == "PROPFIND", request.url.absoluteString == Self.principal else {
                        return nil
                    }
                    let asksWho = FakeICloud.body(request).contains("calendar-user-address-set")
                    return FakeICloud.xml(asksWho ? owner ?? Self.ownerAnswer() : Self.homeAnswer)
                },
                FakeICloud.route("PROPFIND", Self.home, FakeICloud.xml(calendars)),
                { state.answer($0) },
            ])
    }

    public var requests: [DAVRequest] { iCloud.requests }
    public var reports: [DAVRequest] { requests.filter { $0.method == "REPORT" } }
    public var writes: [DAVRequest] {
        requests.filter { !["PROPFIND", "REPORT", "GET"].contains($0.method) }
    }

    public subscript(name: String) -> Event? {
        get { state.events.withLock { $0[name] } }
        set { state.events.withLock { $0[name] = newValue } }
    }

    private final class State: Sendable {
        let events: Mutex<[String: Event]>

        init(_ events: [String: Event]) { self.events = Mutex(events) }

        func answer(_ request: DAVRequest) -> DAVResponse? {
            let url = request.url.absoluteString
            guard url.hasPrefix(home) else { return nil }
            let path = String(url.dropFirst(home.count))
            return events.withLock { events in
                switch request.method {
                case "REPORT":
                    let body = FakeICloud.body(request)
                    if body.contains("sync-collection") { return nil }
                    let own = events.filter { $0.key.hasPrefix(path) }.sorted { $0.key < $1.key }
                    let wanted =
                        body.contains("calendar-multiget")
                        ? own.filter { body.contains("<d:href>/123456/calendars/\($0.key)</d:href>") } : own
                    return FakeICloud.xml(eventsAnswer(wanted.map { ($0.key, $0.value) }))
                case "PUT":
                    let stored = events[path]
                    if let match = request.headers["If-Match"], match != stored?.etag {
                        return DAVResponse(status: 412)
                    }
                    if request.headers["If-None-Match"] == "*", stored != nil {
                        return DAVResponse(status: 412)
                    }
                    events[path] = Event(data: FakeICloud.body(request), etag: "\"etag-2\"")
                    return DAVResponse(status: stored == nil ? 201 : 204, headers: ["etag": "\"etag-2\""])
                case "DELETE":
                    guard let stored = events[path] else { return DAVResponse(status: 404) }
                    if let match = request.headers["If-Match"], match != stored.etag {
                        return DAVResponse(status: 412)
                    }
                    events[path] = nil
                    return DAVResponse(status: 204)
                default:
                    return nil
                }
            }
        }
    }

    // MARK: Answers

    public static func response(_ href: String, _ properties: String) -> String {
        "<response><href>\(href)</href>\(FakeICloud.ok(properties))</response>"
    }

    private static let principalAnswer = FakeICloud.multistatus(
        response("/", "<current-user-principal><href>/123456/principal/</href></current-user-principal>"))

    /// iCloud writes the home with an explicit port.
    private static let homeAnswer = FakeICloud.multistatus(
        response(
            "/123456/principal/",
            "<cal:calendar-home-set><href xmlns=\"DAV:\">https://p42-caldav.icloud.com:443/123456/calendars/"
                + "</href></cal:calendar-home-set>"))

    /// The principal's name and calendar addresses, the preferred one marked.
    public static func ownerAnswer(
        name: String = "Adam Example",
        addresses: [(String, preferred: Bool)] = [
            ("mailto:other@me.com", false), ("mailto:me@icloud.com", true),
            ("/123456/principal/", false),
        ]
    ) -> String {
        let hrefs = addresses.map { "<href\($0.preferred ? " preferred=\"1\"" : "")>\($0.0)</href>" }.joined()
        return FakeICloud.multistatus(
            response(
                "/123456/principal/",
                "<displayname>\(name)</displayname><cal:calendar-user-address-set>\(hrefs)"
                    + "</cal:calendar-user-address-set>"))
    }

    private static func calendarsAnswer(_ subscription: Subscription, _ tokens: [String: String]) -> String {
        func token(_ id: String) -> String { tokens[id].map { "<sync-token>\($0)</sync-token>" } ?? "" }
        let zone =
            "BEGIN:VCALENDAR\nVERSION:2.0\nBEGIN:VTIMEZONE\nTZID:Europe/London\nEND:VTIMEZONE\nEND:VCALENDAR"
        var inner =
            response("/123456/calendars/", "<resourcetype><collection/></resourcetype>")
                + """
                <response>
                  <href>/123456/calendars/home/</href>
                  <propstat><prop>
                    <resourcetype><collection/><cal:calendar/></resourcetype>
                    <displayname>Home</displayname>
                    <cal:calendar-description>Family stuff</cal:calendar-description>
                    <calendar-color xmlns="http://apple.com/ns/ical/" symbolic-color="custom">#34AADCFF</calendar-color>
                    <cal:calendar-timezone>\(zone)</cal:calendar-timezone>
                    <cal:supported-calendar-component-set><cal:comp name="VEVENT"/></cal:supported-calendar-component-set>
                    <current-user-privilege-set><privilege><read/></privilege><privilege><write/></privilege></current-user-privilege-set>
                    \(token("home"))
                  </prop><status>HTTP/1.1 200 OK</status></propstat>
                  <propstat><prop><getctag/></prop><status>HTTP/1.1 404 Not Found</status></propstat>
                </response>
                """
            + response(
                "/123456/calendars/ABC-DEF/",
                "<resourcetype><collection/><cal:calendar/></resourcetype>"
                    + "<displayname>Shared &amp; Work</displayname>"
                    + "<cal:supported-calendar-component-set><cal:comp name=\"VEVENT\"/>"
                    + "</cal:supported-calendar-component-set>"
                    + "<current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>"
                    + token("ABC-DEF"))
            + response(
                "/123456/calendars/tasks/",
                "<resourcetype><collection/><cal:calendar/></resourcetype><displayname>Reminders</displayname>"
                    + "<cal:supported-calendar-component-set><cal:comp name=\"VTODO\"/>"
                    + "</cal:supported-calendar-component-set>")
            + response(
                "/123456/calendars/inbox/", "<resourcetype><collection/><cal:schedule-inbox/></resourcetype>")
        if case .listed(let feed) = subscription {
            let source = feed.map {
                "<source xmlns=\"http://calendarserver.org/ns/\"><href>\($0)</href></source>"
            }
            inner += response(
                "/123456/calendars/sub-1234/",
                "<resourcetype><collection/><subscribed xmlns=\"http://calendarserver.org/ns/\"/></resourcetype>"
                    + "<displayname>Google Work</displayname>"
                    + "<calendar-color xmlns=\"http://apple.com/ns/ical/\">#FF2968FF</calendar-color>"
                    + "<current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>"
                    + (source ?? ""))
        }
        return FakeICloud.multistatus(inner)
    }

    private static func eventsAnswer(_ events: [(String, Event)]) -> String {
        FakeICloud.multistatus(
            events.map { name, event in
                response(
                    "/123456/calendars/\(name)",
                    (event.etag.map { "<getetag>\(escaped($0))</getetag>" } ?? "")
                        + "<cal:calendar-data>\(escaped(event.data))</cal:calendar-data>")
            }.joined())
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    }
}
