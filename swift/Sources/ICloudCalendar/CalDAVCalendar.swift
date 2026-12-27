import DAVKit
import Foundation
import ICloudCore

/// One account's calendars over CalDAV, for one tool call.
///
/// Reads send only PROPFIND and REPORT, plus GET of a file stored in iCloud for one of the user's
/// own events. A subscribed calendar's events come from its feed, fetched without credentials from
/// the address iCloud gives.
struct CalDAVCalendar: CalendarReading {
    let dav: DAVClient
    let feeds: FeedFetcher
    /// PRODID of the calendars this writes.
    var productID = "-//icloud-mcp//EN"
    /// The time a write is stamped with, and the UID of a new event.
    var clock: @Sendable () -> Date = { Date() }
    var newUID: @Sendable () -> String = { UUID().uuidString.uppercased() }

    /// The most two time zones' clocks can differ: UTC+14 against UTC-12.
    private static let maxZoneDifference: TimeInterval = 26 * 60 * 60
    /// Calendars read at once.
    private static let concurrency = 4

    /// A calendar and where it is.
    struct Located: Sendable {
        var url: URL
        var calendar: CalendarCollection
    }

    // MARK: Calendars and the owner

    func principal() async throws -> CalendarPrincipal {
        try await owner()
    }

    private func owner() async throws(ICloudError) -> CalendarPrincipal {
        let answer = try await dav.propfind(
            try await dav.principalURL(),
            depth: .resource,
            body: "<d:propfind \(dav.service.namespaces)><d:prop><d:displayname/>"
                + "<s:calendar-user-address-set/></d:prop></d:propfind>"
        )
        let first = answer.responses.first
        let hrefs = first?.property("calendar-user-address-set")?.all("href") ?? []
        let preferred = hrefs.filter { $0.attributes["preferred"] == "1" }
        let others = hrefs.filter { $0.attributes["preferred"] != "1" }
        var emails: [String] = []
        for href in preferred + others {
            guard let text = href.text, text.lowercased().hasPrefix("mailto:") else { continue }
            let email = String(text.dropFirst("mailto:".count))
            if !emails.contains(where: { $0.unicodeScalars.elementsEqual(email.unicodeScalars) }) {
                emails.append(email)
            }
        }
        return CalendarPrincipal(displayName: first?.text("displayname"), emails: emails)
    }

    /// Every address that is the account owner: the principal's plus any the caller names.
    func ownerEmails(_ extra: [String]) async throws(ICloudError) -> Set<String> {
        Set((try await owner().emails + extra).map { Values.trim($0).lowercased() })
    }

    func calendars() async throws -> [CalendarCollection] {
        try await located().map(\.calendar)
    }

    /// Every calendar in the home: not the inbox, outbox or notification collections.
    func located() async throws(ICloudError) -> [Located] {
        let home = try await dav.home()
        let answer = try await dav.propfind(home, depth: .members, body: CalendarProperties.request)
        let own = DAVURL.normalise(home)
        return answer.responses.compactMap { response in
            guard let url = answer.url(of: response), DAVURL.normalise(url) != own,
                let calendar = CalendarProperties.collection(id: CalendarResource.name(of: url), response)
            else { return nil }
            return Located(url: url, calendar: calendar)
        }
    }

    // MARK: Events

    /// What one calendar gave.
    private struct Part: Sendable {
        var events: [ExpandedEvent] = []
        var unreadable: [UnreadableEvent] = []
        var unavailable: [UnavailableCalendar] = []
    }

    func events(_ query: EventQuery) async throws -> EventListing {
        let all = try await located().filter(\.calendar.holdsEvents)
        var selected = all
        if let ids = query.calendarIDs {
            let unknown = ids.filter { id in !all.contains { $0.calendar.id == id } }
            if !unknown.isEmpty { throw ICloudError.notFound(Self.unknownCalendars(unknown, all)) }
            selected = all.filter { ids.contains($0.calendar.id) }
        }

        // A few calendars at a time, each answer kept in the calendars' order.
        let wanted = selected
        let parts = try await withThrowingTaskGroup(of: (Int, Part).self) { group in
            var parts = [Part?](repeating: nil, count: wanted.count)
            var next = 0
            while next < min(Self.concurrency, wanted.count) {
                let index = next
                next += 1
                group.addTask { (index, try await self.read(wanted[index], query)) }
            }
            while let (index, part) = try await group.next() {
                parts[index] = part
                if next < wanted.count {
                    let index = next
                    next += 1
                    group.addTask { (index, try await self.read(wanted[index], query)) }
                }
            }
            return parts
        }

        var listing = EventListing(events: [])
        for part in parts.compactMap({ $0 }) {
            listing.events += part.events
            listing.unreadableEvents += part.unreadable
            listing.unavailableCalendars += part.unavailable
        }
        listing.events = Self.sorted(listing.events)
        if listing.events.contains(where: { !$0.attendance.attendees.isEmpty }) {
            let me = try await ownerEmails(query.myEmails)
            for index in listing.events.indices {
                listing.events[index].event.myResponse = EventReader.myResponse(
                    listing.events[index].attendance, me: me)
            }
        }
        return listing
    }

    /// By start, then title. Events that tie keep the order they were read in.
    private static func sorted(_ events: [ExpandedEvent]) -> [ExpandedEvent] {
        let english = Locale(identifier: "en")
        return events.enumerated().sorted { a, b in
            if a.element.start != b.element.start { return a.element.start < b.element.start }
            let order = (a.element.event.title ?? "").compare(b.element.event.title ?? "", locale: english)
            return order == .orderedSame ? a.offset < b.offset : order == .orderedAscending
        }.map(\.element)
    }

    /// Callers often pass a calendar's name, so a name that matches is answered with the id to use.
    private static func unknownCalendars(_ unknown: [String], _ all: [Located]) -> String {
        let hints = unknown.flatMap { given in
            all.map(\.calendar).filter {
                guard let name = $0.displayName else { return false }
                return Values.trim(name).lowercased() == Values.trim(given).lowercased()
            }.map { "\"\($0.displayName ?? "")\" has the id \($0.id)" }
        }
        return "Unknown calendar id(s): \(unknown.joined(separator: ", ")). "
            + (hints.isEmpty ? "" : "calendarIds takes ids, not names: \(hints.joined(separator: "; ")). ")
            + "Use calendar_list_calendars to find the ids."
    }

    private func read(_ located: Located, _ query: EventQuery) async throws(ICloudError) -> Part {
        let calendar = located.calendar
        let format = EventFormat(displayTimeZone: query.displayTimeZone, rangeTimeZone: query.rangeTimeZone)
        var part = Part()
        func unreadable(_ titles: [String?]) -> [UnreadableEvent] {
            titles.map {
                UnreadableEvent(calendarID: calendar.id, calendarName: calendar.displayName, title: $0)
            }
        }

        if calendar.subscription != nil {
            // A feed that fails shouldn't hide every other calendar: skip it and say so.
            do throws(CalendarFeedError) {
                let ics = try await feed(of: calendar)
                let source = EventSource(
                    id: EventID(rawValue: calendar.id), calendarID: calendar.id,
                    calendarName: calendar.displayName)
                guard
                    let found = EventReader.expandFeed(
                        ics, source: source, range: query.range, format: format, text: query.text)
                else { throw CalendarFeedError("The subscribed calendar’s feed is not readable iCalendar") }
                part.events = found.events
                part.unreadable = unreadable(found.unreadable)
            } catch {
                part.unavailable = [
                    UnavailableCalendar(
                        calendarID: calendar.id, name: calendar.displayName, reason: error.message)
                ]
            }
            return part
        }

        for object in try await resources(in: located.url, over: query.range) {
            let id = EventID(rawValue: "\(calendar.id)/\(CalendarResource.name(of: object.url))")
            let found = EventReader.expand(
                object.data,
                source: EventSource(id: id, calendarID: calendar.id, calendarName: calendar.displayName),
                range: query.range, format: format, text: query.text)
            part.events += found.events
            part.unreadable += unreadable(found.unreadable)
        }
        return part
    }

    /// The feed of a subscribed calendar.
    private func feed(of calendar: CalendarCollection) async throws(CalendarFeedError) -> String {
        guard let feed = calendar.subscription?.feed else {
            throw CalendarFeedError("iCloud did not return the subscribed calendar’s feed address")
        }
        return try await feeds.fetch(feed)
    }

    /// Every event resource in a calendar with at least one instance in the range. Recurring events
    /// come back once, unexpanded.
    ///
    /// The server places all-day and floating events in a zone of its own choosing (the calendar's),
    /// which may not be the caller's. So the filter is wider than the range, and events just outside
    /// it come back too: `EventReader.expand` filters by the caller's zone.
    private func resources(
        in calendar: URL, over range: Range<Date>
    ) async throws(ICloudError) -> [DAVResource] {
        let from = ZoneClock.formatCalDAV(
            EventReader.milliseconds(range.lowerBound - Self.maxZoneDifference))
        let to = ZoneClock.formatCalDAV(EventReader.milliseconds(range.upperBound + Self.maxZoneDifference))
        let body = """
            <s:calendar-query \(dav.service.namespaces)>
              <d:prop><d:getetag/><s:calendar-data/></d:prop>
              <s:filter>
                <s:comp-filter name="VCALENDAR">
                  <s:comp-filter name="VEVENT">
                    <s:time-range start="\(from)" end="\(to)"/>
                  </s:comp-filter>
                </s:comp-filter>
              </s:filter>
            </s:calendar-query>
            """
        return dav.resources(in: try await dav.report(calendar, body: body))
    }

    private static func noEvent(_ id: EventID) -> String {
        "No event with id \(id.rawValue). Use calendar_list_events or calendar_search_events to find ids."
    }

    /// An event's resource, or its calendar's feed.
    private enum Stored {
        case resource(DAVResource)
        case feed(String)

        var ics: String {
            switch self {
            case .resource(let resource): resource.data
            case .feed(let ics): ics
            }
        }
    }

    private func stored(_ id: EventID) async throws -> (Stored, EventSource) {
        let home = try await dav.home()
        let (calendarID, url) = try CalendarResource.event(id, in: home)
        let calendar = try await located().first { $0.calendar.id == calendarID }?.calendar
        let source = EventSource(id: id, calendarID: calendarID, calendarName: calendar?.displayName)
        if let calendar, calendar.subscription != nil {
            return (.feed(try await feed(of: calendar)), source)
        }
        guard let resource = try await dav.resource(at: url) else {
            throw ICloudError.notFound(Self.noEvent(id))
        }
        return (.resource(resource), source)
    }

    func event(_ id: EventID, recurrenceID: String?, options: EventReadOptions) async throws -> EventRecord {
        let (stored, source) = try await stored(id)
        let format = EventFormat(
            displayTimeZone: options.displayTimeZone, rangeTimeZone: options.listedTimeZone)
        var found: EventDetail?
        var feedOwner: String?
        var version: String?
        switch stored {
        case .feed(let ics):
            feedOwner = EventReader.feedOwner(of: ics)
            found = EventReader.findInFeed(ics, source: source, recurrenceID: recurrenceID, format: format)
            if found == nil && recurrenceID == nil { throw ICloudError.notFound(Self.noEvent(id)) }
        case .resource(let resource):
            version = resource.etag
            found = EventReader.find(
                resource.data, source: source, recurrenceID: recurrenceID, format: format)
        }
        guard var event = found else {
            throw ICloudError.notFound(
                recurrenceID.map { "Event \(id.rawValue) has no occurrence \($0)" }
                    ?? "Event \(id.rawValue) has no readable VEVENT")
        }
        if !event.attendees.isEmpty {
            let me = try await ownerEmails(options.myEmails)
            event.summary.myResponse = EventReader.myResponse(Self.attendance(event, feedOwner), me: me)
        }
        return EventRecord(event: event, version: version)
    }

    private static func attendance(_ event: EventDetail, _ feedOwner: String?) -> EventAttendance {
        func lower(_ email: String?) -> String? {
            guard let email else { return nil }
            let text = Values.trim(email).lowercased()
            return text.isEmpty ? nil : text
        }
        return EventAttendance(
            organizer: lower(event.organizer?.email),
            attendees: event.attendees.compactMap { attendee in
                lower(attendee.person.email).map {
                    .init(email: $0, status: attendee.status ?? "needs-action")
                }
            },
            feedOwner: feedOwner
        )
    }

    // MARK: Attachments

    func attachment(
        _ index: Int,
        of id: EventID,
        recurrenceID: String?,
        options: EventReadOptions,
        maxBytes: Int
    ) async throws -> EventAttachmentContent {
        let (stored, source) = try await stored(id)
        let format = EventFormat(
            displayTimeZone: options.displayTimeZone, rangeTimeZone: options.listedTimeZone)
        var subscribed = false
        if case .feed = stored { subscribed = true }
        guard
            let all = EventReader.attachments(
                stored.ics, recurrenceID: recurrenceID, format: format, feed: subscribed ? source : nil)
        else {
            throw ICloudError.notFound(
                recurrenceID.map { "Event \(id.rawValue) has no occurrence \($0)" } ?? Self.noEvent(id))
        }
        guard index >= 1, index <= all.count else {
            throw ICloudError.notFound(
                all.isEmpty
                    ? "This event has no attachments."
                    : "This event has \(all.count) attachment(s); there is no index \(index). "
                        + "Use calendar_get_event to list them.")
        }
        let found = all[index - 1]
        func checkSize() throws(ICloudError) {
            if let size = found.attachment.size, size > maxBytes {
                throw .limitExceeded(
                    "The attachment is at least \(DAVClient.formatBytes(size)), over the "
                        + "\(DAVClient.formatBytes(maxBytes)) limit, so it was not downloaded.")
            }
        }

        if let base64 = found.base64 {
            try checkSize()
            return EventAttachmentContent(attachment: found.attachment, data: Self.decode(base64: base64))
        }
        // A feed is someone else's file: an address in it is never fetched with the user's credentials.
        if let managed = found.managedURL, !subscribed {
            try checkSize()
            guard let url = URL(string: managed) else {
                throw ICloudError.refused("Refusing to contact an invalid URL")
            }
            let download = try await dav.download(url, maxBytes: maxBytes)
            return EventAttachmentContent(
                attachment: found.attachment, data: download.data, contentType: download.contentType)
        }
        throw ICloudError.refused(
            "Attachment \(found.attachment.index) is a link, which is not downloaded: "
                + (found.attachment.url ?? "no address"))
    }

    /// Base64 as Node reads it: characters outside the alphabet are skipped and padding is optional.
    static func decode(base64 text: String) -> Data {
        var kept: [UInt8] = []
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "-"): kept.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): kept.append(UInt8(ascii: "/"))
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"):
                kept.append(byte)
            default: continue
            }
        }
        if kept.count % 4 == 1 { kept.removeLast() }
        while kept.count % 4 != 0 { kept.append(UInt8(ascii: "=")) }
        return Data(base64Encoded: Data(kept)) ?? Data()
    }

    // MARK: Changes

    func changes(
        in calendarID: String,
        since syncToken: String,
        limit: Int,
        displayTimeZone: String?
    ) async throws -> CalendarChanges {
        let calendar = try CalendarResource.calendar(calendarID, in: try await dav.home())
        guard
            case .changes(let token, let changed, let removed) = try await dav.syncCollection(
                calendar, token: syncToken)
        else { return .expired }

        func isEvent(_ url: URL) -> Bool { url.absoluteString.hasSuffix(".ics") }
        func id(_ url: URL) -> EventID {
            EventID(rawValue: "\(calendarID)/\(CalendarResource.name(of: url))")
        }
        let changedURLs = changed.filter(isEvent)
        let format = EventFormat(displayTimeZone: displayTimeZone, rangeTimeZone: displayTimeZone ?? "UTC")
        let records = try await dav.multiget(in: calendar, urls: Array(changedURLs.prefix(limit)))
            .compactMap { object -> EventRecord? in
                let source = EventSource(id: id(object.url), calendarID: calendarID)
                return EventReader.find(object.data, source: source, recurrenceID: nil, format: format)
                    .map { EventRecord(event: $0, version: object.etag) }
            }
        return .changes(
            token: token, changed: records, changedCount: changedURLs.count,
            removed: removed.filter(isEvent).map(id))
    }

    // MARK: Connection check

    func diagnose() async -> DAVDiagnosis {
        var log = DiagnosisLog()
        let principal = await log.step("find principal") { try await dav.principalURL() }
        var home: URL?
        if principal != nil {
            home = await log.step("find calendar home") { try await dav.home() }
        }
        var calendars: [CalendarCollection]?
        if home != nil {
            calendars = await log.step("list calendars", detail: Self.describe) {
                try await located().map(\.calendar).filter(\.holdsEvents)
            }
        }
        return DAVDiagnosis(
            ok: calendars != nil,
            host: DAVURL.host(of: dav.startURL) ?? "",
            homeHost: home.flatMap(DAVURL.host(of:)),
            steps: log.steps
        )
    }

    private static func describe(_ calendars: [CalendarCollection]) -> String? {
        let subscribed = calendars.filter { $0.subscription != nil }
        if subscribed.isEmpty { return "\(calendars.count) calendars" }
        let withFeed = subscribed.filter { $0.subscription?.feed != nil }.count
        return
            "\(calendars.count) calendars (\(subscribed.count) subscribed, \(withFeed) with a feed address)"
    }
}
