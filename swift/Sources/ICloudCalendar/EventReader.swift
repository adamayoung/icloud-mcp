import ContentLineKit
import Crypto
public import Foundation
import ICalRecurrence
import ICloudCore

/// Where an event lives, used to build ids and labels.
public struct EventSource: Sendable, Equatable {
    /// `<calendarId>/<resource>.ics`, stable across calls.
    public var id: EventID
    public var calendarID: String
    public var calendarName: String?

    public init(id: EventID, calendarID: String, calendarName: String? = nil) {
        self.id = id
        self.calendarID = calendarID
        self.calendarName = calendarName
    }
}

/// How times are shown and read.
public struct EventFormat: Sendable, Equatable {
    /// IANA zone to show times in. When nil, timed events use their own zone, and floating times
    /// are left without an offset.
    public var displayTimeZone: String?
    /// Zone that floating times and all-day dates are read in when filtering by range.
    public var rangeTimeZone: String

    public init(displayTimeZone: String? = nil, rangeTimeZone: String = "UTC") {
        self.displayTimeZone = displayTimeZone
        self.rangeTimeZone = rangeTimeZone
    }
}

/// The occurrences of one `.ics` resource or feed, and the titles of events that could not be read.
public struct ExpandedEvents: Sendable, Equatable {
    public var events: [ExpandedEvent]
    /// The title, if known, of each event left out because it could not be read.
    public var unreadable: [String?]

    public init(events: [ExpandedEvent] = [], unreadable: [String?] = []) {
        self.events = events
        self.unreadable = unreadable
    }
}

/// An attachment with what it takes to read it. Never returned to a caller as it is.
struct AttachmentData: Sendable, Equatable {
    var attachment: EventAttachment
    /// Base64 data of an inline attachment.
    var base64: String?
    /// Download address of a file stored in iCloud.
    var managedURL: String?
}

/// Reads events out of iCalendar text: expands repeating events over a range and describes one
/// event in full. Pure: nothing here talks to iCloud. It gives what the TypeScript `events.ts`
/// gives, which is what ical.js makes of the file, right or wrong.
public enum EventReader {
    /// Hard cap on recurrence steps per event, so a broken RRULE can't spin forever.
    static let maxRecurrenceSteps = 50_000

    static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    static func date(_ milliseconds: Int) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    // MARK: Zones and instants

    /// The TZID parameter of DTSTART, used when the resource has no VTIMEZONE for it.
    static func declaredZone(_ event: ParsedEvent) -> String? {
        event.component.firstProperty("dtstart").flatMap { Values.nonEmptyParameter($0, "tzid") }
    }

    /// IANA zone of a time, if it has one we can name.
    private static func zoneName(_ time: ICalTime, fallback: String?) -> String? {
        if time.isDate { return nil }
        let tzid = time.zone.tzid
        if tzid == "UTC" || tzid == "Z" { return "UTC" }
        if !tzid.isEmpty, tzid != "floating", ZoneClock.isValidTimeZone(tzid) { return tzid }
        if let fallback, ZoneClock.isValidTimeZone(fallback) { return fallback }
        return nil
    }

    private static func wallClock(_ time: ICalTime) -> WallClock {
        WallClock(
            year: time.year, month: time.month, day: time.day,
            hour: time.hour, minute: time.minute, second: time.second)
    }

    struct Reader {
        let document: CalendarDocument
        let format: EventFormat

        /// Milliseconds since 1970 for a time. Floating times and dates are read in the range zone.
        func epoch(_ time: ICalTime, fallback: String?) throws -> Int {
            let tzid = time.zone.tzid
            if time.isDate { return try ZoneClock.epoch(of: wallClock(time), in: format.rangeTimeZone) }
            if tzid == "UTC" || tzid == "Z" { return try time.unixTime() * 1000 }
            if document.hasZoneRules(time) { return try time.unixTime() * 1000 }
            // TZID without a VTIMEZONE: fall back to the system's zone data.
            let zone = zoneName(time, fallback: fallback)
            return try ZoneClock.epoch(of: wallClock(time), in: zone ?? format.rangeTimeZone)
        }

        func formatted(_ time: ICalTime, fallback: String?) throws -> (value: String, zone: String?) {
            if time.isDate {
                return (ZoneClock.formatDate(year: time.year, month: time.month, day: time.day), nil)
            }
            let zone = zoneName(time, fallback: fallback)
            if zone == nil && format.displayTimeZone == nil {
                if document.hasZoneRules(time) {
                    // A real zone without an IANA name, as Outlook writes them: say which instant it is.
                    let instant = try epoch(time, fallback: fallback)
                    return (ZoneClock.formatWithOffset(wallClock(time), instant), nil)
                }
                return (ZoneClock.formatFloating(wallClock(time)), nil)
            }
            let instant = try epoch(time, fallback: fallback)
            return (try ZoneClock.formatInstant(instant, in: format.displayTimeZone ?? zone ?? "UTC"), zone)
        }

        /// `recurrenceId` as shown to callers: a date for all-day series, else a UTC instant.
        func recurrenceID(_ time: ICalTime, fallback: String?) throws -> String {
            if time.isDate { return ZoneClock.formatDate(year: time.year, month: time.month, day: time.day) }
            return ZoneClock.formatUTC(try epoch(time, fallback: fallback))
        }

        // MARK: Expanding

        /// Calls `found` with each occurrence of a series that overlaps `[rangeStart, rangeEnd)`.
        func occurrences(
            of series: EventSeries,
            from rangeStart: Int,
            to rangeEnd: Int,
            onUnreadable: (String?) -> Void,
            found: (Occurrence) throws -> Void
        ) throws {
            let event = series.master
            let fallback = declaredZone(event)
            func overlaps(_ start: ICalTime, _ end: ICalTime) throws -> Bool {
                let s = try epoch(start, fallback: fallback)
                let e = try epoch(end, fallback: fallback)
                // Zero-length events count if they start inside the range.
                return e > s ? s < rangeEnd && e > rangeStart : s >= rangeStart && s < rangeEnd
            }

            if !event.isRecurring {
                let start = try event.start()
                let end = try event.end()
                if try overlaps(start, end) {
                    let recurrenceID = event.isRecurrenceException ? try event.recurrenceID() : nil
                    try found(Occurrence(event: event, start: start, end: end, recurrenceID: recurrenceID))
                }
                return
            }

            // Overrides can move an occurrence later than its original slot, so look a little past the end.
            let iterator = try series.iterator()
            let lookahead = 366 * 24 * 60 * 60 * 1000
            for _ in 0..<maxRecurrenceSteps {
                guard let next = try iterator.next() else { return }
                if try epoch(next, fallback: fallback) >= rangeEnd + lookahead { return }
                let occurrence: Occurrence
                let inRange: Bool
                do {
                    occurrence = try series.occurrence(at: next)
                    inRange = try overlaps(occurrence.start, occurrence.end)
                } catch {
                    // One changed occurrence with bad times shouldn't hide the rest of the series.
                    guard let override = series.override(at: next) else { throw error }
                    onUnreadable(override.title)
                    continue
                }
                if inRange { try found(occurrence) }
            }
        }

        func summary(_ occurrence: Occurrence, _ series: EventSeries, _ source: EventSource) throws
            -> EventSummary
        {
            let fallback = declaredZone(series.master)
            let start = try formatted(occurrence.start, fallback: fallback)
            let end = try formatted(occurrence.end, fallback: fallback)
            let component = occurrence.event.component
            return EventSummary(
                id: source.id,
                calendarID: source.calendarID,
                calendarName: source.calendarName,
                uid: occurrence.event.uid,
                recurrenceID: try occurrence.recurrenceID.map { try recurrenceID($0, fallback: fallback) },
                recurring: series.master.isRecurring || occurrence.recurrenceID != nil,
                title: occurrence.event.title,
                time: EventTime(
                    start: start.value, end: end.value, allDay: occurrence.start.isDate, timeZone: start.zone),
                location: Values.nonEmpty(component.firstProperty("location")),
                status: status(component),
                myResponse: nil
            )
        }

        func expand(
            _ all: [EventSeries],
            source: (EventSeries) -> EventSource,
            from rangeStart: Int,
            to rangeEnd: Int,
            text: String?,
            feedOwner: String?,
            into result: inout ExpandedEvents
        ) {
            let needle = text.map(Values.folded)
            for series in all {
                var unreadable: [String?] = []
                var events: [ExpandedEvent] = []
                do {
                    let fallback = declaredZone(series.master)
                    let source = source(series)
                    try occurrences(
                        of: series, from: rangeStart, to: rangeEnd, onUnreadable: { unreadable.append($0) }
                    ) {
                        occurrence in
                        if let needle, !searchableText(occurrence.event).contains(needle) { return }
                        events.append(
                            ExpandedEvent(
                                event: try summary(occurrence, series, source),
                                start: date(try epoch(occurrence.start, fallback: fallback)),
                                end: date(try epoch(occurrence.end, fallback: fallback)),
                                busy: isBusy(occurrence.event.component),
                                attendance: attendance(occurrence.event.component, feedOwner: feedOwner)
                            ))
                    }
                } catch {
                    // A missing or malformed DTSTART, DTEND, UNTIL, EXDATE and so on.
                    unreadable.append(series.master.title)
                }
                // What was found before the series failed is kept, as the TypeScript generator does.
                result.events += events
                result.unreadable += unreadable
            }
        }

        // MARK: Finding one event

        func locate(_ all: [EventSeries], recurrenceID wanted: String?) throws -> (Occurrence, EventSeries)? {
            guard let first = all.first else { return nil }
            guard let wanted else {
                let event = first.master
                let occurrence = Occurrence(
                    event: event,
                    start: try event.start(),
                    end: try event.end(),
                    recurrenceID: event.isRecurrenceException ? try event.recurrenceID() : nil
                )
                return (occurrence, first)
            }

            for series in all {
                let event = series.master
                let fallback = declaredZone(event)
                if !event.isRecurring {
                    if event.isRecurrenceException, let id = try event.recurrenceID(),
                        try recurrenceID(id, fallback: fallback) == wanted
                    {
                        return (
                            Occurrence(
                                event: event, start: try event.start(), end: try event.end(), recurrenceID: id
                            ),
                            series
                        )
                    }
                    continue
                }
                let iterator = try series.iterator()
                for _ in 0..<maxRecurrenceSteps {
                    guard let next = try iterator.next() else { break }
                    let id = try recurrenceID(next, fallback: fallback)
                    if id == wanted { return (try series.occurrence(at: next), series) }
                    // recurrenceId is either a date or a UTC instant; once past it, stop.
                    if jsGreater(id, wanted) { break }
                }
            }
            return nil
        }

        func detail(_ occurrence: Occurrence, _ series: EventSeries, _ source: EventSource) throws
            -> EventDetail
        {
            let component = occurrence.event.component
            let organizer = component.firstProperty("organizer")
            let rule = series.master.component.firstProperty("rrule")
            return EventDetail(
                summary: try summary(occurrence, series, source),
                description: Values.nonEmpty(component.firstProperty("description")),
                url: Values.nonEmpty(component.firstProperty("url")),
                organizer: organizer.map(person),
                attendees: component.properties(named: "attendee").map { attendee in
                    EventAttendee(
                        person: person(attendee),
                        role: Values.parameter(attendee, "role")?.lowercased(),
                        status: Values.parameter(attendee, "partstat")?.lowercased()
                    )
                },
                recurrenceRule: occurrence.recurrenceID == nil ? try rule.flatMap(ruleText) : nil,
                availability: transparency(component) == "TRANSPARENT" ? .free : .busy,
                categories: component.properties(named: "categories").flatMap { property in
                    Values.string(property) == nil ? [] : property.values.compactMap(\.text)
                },
                alarms: try alarms(component),
                attachments: attachments(component).map(\.attachment),
                created: try instant(component, "created"),
                lastModified: try instant(component, "last-modified")
            )
        }

        /// The rule as ical.js prints it, which puts its parts in its own order.
        private func ruleText(_ property: ICalProperty) throws -> String? {
            guard property.type == "recur", let text = property.values.first?.text else { return nil }
            return try ICalRecurrenceRule(icalendar: text).description
        }

        /// A time-valued property as an instant. ical.js reads a floating time as UTC here.
        private func instant(_ component: ICalComponent, _ name: String) throws -> Date? {
            guard let property = component.firstProperty(name),
                property.type == "date" || property.type == "date-time"
            else { return nil }
            guard let time = document.time(of: component, name) else { throw CalendarReadError.unreadable }
            return Date(timeIntervalSince1970: Double(try time.unixTime()))
        }

        /// The event's reminders. Apple stores a placeholder `ACTION:NONE` alarm that never fires, so
        /// it is left out.
        private func alarms(_ component: ICalComponent) throws -> [EventAlarm] {
            var alarms: [EventAlarm] = []
            for alarm in component.components(named: "valarm") {
                var action = alarm.firstProperty("action").flatMap(Values.string).map {
                    Values.trim($0).lowercased()
                }
                if action == "" { action = nil }
                if action == "none" { continue }
                guard let trigger = alarm.firstProperty("trigger") else {
                    alarms.append(EventAlarm(action: action))
                    continue
                }
                switch trigger.type {
                case "duration":
                    guard let text = trigger.values.first?.text else { throw CalendarReadError.unreadable }
                    let seconds = try ICalDuration(icalendar: text).totalSeconds
                    let related = Values.parameter(trigger, "related")?.uppercased()
                    alarms.append(
                        EventAlarm(
                            action: action,
                            minutesBefore: seconds == 0 ? 0 : -Double(seconds) / 60,
                            relativeTo: related == "END" ? .end : .start
                        ))
                case "date", "date-time":
                    alarms.append(EventAlarm(action: action, at: try instant(alarm, "trigger")))
                default:
                    alarms.append(EventAlarm(action: action))
                }
            }
            return alarms
        }
    }

    /// JavaScript's `>` on strings, which compares UTF-16 code units.
    private static func jsGreater(_ left: String, _ right: String) -> Bool {
        right.utf16.lexicographicallyPrecedes(left.utf16)
    }

    // MARK: Fields

    private static func emailOf(_ property: ICalProperty?) -> String? {
        guard let value = property.flatMap(Values.string) else { return nil }
        let email = Values.trim(removingMailto(value, everywhere: false)).lowercased()
        return email.isEmpty ? nil : email
    }

    /// Removes `mailto:` in any case: at the start only, or wherever it occurs.
    private static func removingMailto(_ text: String, everywhere: Bool) -> String {
        let prefix = Array("mailto:".utf16)
        var units = Array(text.utf16)
        var index = 0
        while index + prefix.count <= units.count {
            let matches = zip(units[index...], prefix).allSatisfy { unit, wanted in
                unit == wanted || (unit >= 0x41 && unit <= 0x5A && unit + 0x20 == wanted)
            }
            if matches {
                units.removeSubrange(index..<index + prefix.count)
                if !everywhere { break }
            } else {
                if !everywhere { break }
                index += 1
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func person(_ property: ICalProperty) -> EventPerson {
        let email = Values.string(property).map { removingMailto($0, everywhere: false) }
        return EventPerson(
            name: Values.nonEmptyParameter(property, "cn"),
            email: email?.isEmpty == false ? email : nil
        )
    }

    static func attendance(_ component: ICalComponent, feedOwner: String?) -> EventAttendance {
        let attendees = component.properties(named: "attendee").compactMap {
            attendee -> EventAttendance.Reply? in
            guard let email = emailOf(attendee) else { return nil }
            // RFC 5545: an ATTENDEE without PARTSTAT hasn't answered.
            let partstat = Values.parameter(attendee, "partstat").map(Values.trim) ?? ""
            return EventAttendance.Reply(
                email: email, status: partstat.isEmpty ? "needs-action" : partstat.lowercased())
        }
        return EventAttendance(
            organizer: emailOf(component.firstProperty("organizer")),
            attendees: attendees,
            feedOwner: feedOwner
        )
    }

    /// The owner's reply, given every address that is theirs. Their attendee entry wins (Apple lists
    /// the organizer as an accepted attendee too); otherwise `organizer` if they sent it. Events
    /// without attendees aren't invitations, so they get nil.
    public static func myResponse(_ attendance: EventAttendance, me: Set<String>) -> String? {
        if attendance.attendees.isEmpty { return nil }
        func isMe(_ email: String?) -> Bool {
            guard let email else { return false }
            return me.contains(email) || email == attendance.feedOwner
        }
        if let mine = attendance.attendees.first(where: { isMe($0.email) }) { return mine.status }
        return isMe(attendance.organizer) ? "organizer" : nil
    }

    /// Whose calendar a subscribed feed is, as the address they're invited as. A private feed of one
    /// person's calendar puts that person on every invitation, so the one address on every event
    /// that has attendees is the owner. X-WR-CALNAME settles it when it is an address: it must be on
    /// all of them too.
    ///
    /// Without that, the address could also be someone the owner invites every time. So it takes at
    /// least two invitations that don't all come from one other organizer; otherwise nobody is
    /// inferred, because a wrong guess would show a guest's "no" as the owner's and free the time.
    static func inferFeedOwner(_ document: CalendarDocument) -> String? {
        struct Invitation {
            var uid: String
            var organizer: String?
            var emails: [String]
        }
        let invited = document.events.compactMap { component -> Invitation? in
            let attendance = attendance(component, feedOwner: nil)
            guard !attendance.attendees.isEmpty else { return nil }
            let uid = component.firstProperty("uid").flatMap(Values.string) ?? ""
            return Invitation(
                uid: uid, organizer: attendance.organizer, emails: attendance.attendees.map(\.email))
        }
        guard let first = invited.first else { return nil }
        let rest = invited.dropFirst()
        var unique: [String] = []
        for email in first.emails
        where rest.allSatisfy({ $0.emails.contains(email) }) && !unique.contains(email) {
            unique.append(email)
        }

        if let name = emailOf(document.root.firstProperty("x-wr-calname")), looksLikeAddress(name) {
            return unique.contains(name) ? name : nil
        }
        guard unique.count == 1, let only = unique.first else { return nil }
        if Set(invited.map(\.uid)).count < 2 { return nil }
        let sameSender = rest.allSatisfy { $0.organizer == first.organizer }
        return sameSender && first.organizer != nil && first.organizer != only ? nil : only
    }

    /// `x@y` with no white space and one `@`.
    private static func looksLikeAddress(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.contains(where: \.isJavaScriptWhitespace),
            scalars.filter({ $0 == "@" }).count == 1,
            scalars.first != "@", scalars.last != "@"
        else { return false }
        return true
    }

    /// `tentative`, `confirmed` or `cancelled`. Apple Calendar only writes STATUS on invitations, so
    /// an event without one is reported as `confirmed`, which is how Calendar shows it.
    private static func status(_ component: ICalComponent) -> String {
        let status = component.firstProperty("status").flatMap(Values.string).map(Values.trim) ?? ""
        return status.isEmpty ? "confirmed" : status.lowercased()
    }

    private static func transparency(_ component: ICalComponent) -> String? {
        component.firstProperty("transp").flatMap(Values.string)
    }

    private static func isBusy(_ component: ICalComponent) -> Bool {
        transparency(component) != "TRANSPARENT"
            && component.firstProperty("status").flatMap(Values.string) != "CANCELLED"
    }

    /// Folded text the `text` filter searches in.
    private static func searchableText(_ event: ParsedEvent) -> String {
        let component = event.component
        var parts: [String?] = ["summary", "location", "description"].map {
            component.firstProperty($0).flatMap(Values.string)
        }
        for person in component.properties(named: "organizer") + component.properties(named: "attendee") {
            parts.append(Values.parameter(person, "cn"))
            parts.append(Values.string(person))
        }
        for property in component.properties(named: "categories") where Values.string(property) != nil {
            parts += property.values.map(\.text)
        }
        return Values.folded(
            removingMailto(parts.compactMap { $0 }.joined(separator: "\n"), everywhere: true))
    }

    /// The ATTACH properties of an event, in order.
    static func attachments(_ component: ICalComponent) -> [AttachmentData] {
        component.properties(named: "attach").enumerated().map { offset, property in
            let filename =
                Values.nonEmptyParameter(property, "filename")
                ?? Values.nonEmptyParameter(property, "x-apple-filename")
                ?? Values.nonEmptyParameter(property, "x-filename")
            var declared: Int?
            if let size = Values.nonEmptyParameter(property, "size"),
                size.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let number = Int(size),
                number <= 9_007_199_254_740_991
            {
                declared = number
            }
            var attachment = EventAttachment(
                index: offset + 1,
                filename: filename,
                mimeType: Values.nonEmptyParameter(property, "fmttype")?.lowercased(),
                size: declared,
                source: .link
            )
            let value = property.values.first?.text ?? ""
            if property.type == "binary"
                || Values.nonEmptyParameter(property, "encoding")?.uppercased() == "BASE64"
            {
                let base64 = String(
                    String.UnicodeScalarView(value.unicodeScalars.filter { !$0.isJavaScriptWhitespace }))
                attachment.source = .inline
                attachment.size = base64ByteLength(base64)
                return AttachmentData(attachment: attachment, base64: base64)
            }
            let uri = Values.string(property).map(Values.trim) ?? ""
            if Values.nonEmptyParameter(property, "managed-id") != nil,
                let parts = URLComponents(string: uri),
                parts.scheme?.lowercased() == "https", let host = parts.host, HostRule.isICloudHost(host)
            {
                attachment.source = .icloud
                return AttachmentData(attachment: attachment, managedURL: uri)
            }
            if filename == nil {
                let last = uri.unicodeScalars.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" })
                    .last
                attachment.filename = last.map { String(String.UnicodeScalarView($0)) }
            }
            attachment.url = uri.isEmpty ? nil : uri
            return AttachmentData(attachment: attachment)
        }
    }

    /// The decoded size Node reports for base64 text, without decoding it.
    private static func base64ByteLength(_ text: String) -> Int {
        let units = Array(text.utf16)
        var length = units.count
        if length > 0, units[length - 1] == 0x3D { length -= 1 }
        if length > 1, units[length - 1] == 0x3D { length -= 1 }
        return length * 3 / 4
    }

    /// The resource name a feed event gets in its id, `<hash of UID>.ics`. A feed is one big
    /// VCALENDAR, so there is no resource per event; hashing the UID gives a stable, path-safe name.
    public static func feedResourceName(uid: String) -> String {
        let digest = SHA256.hash(data: Data(uid.utf8))
        let hex = digest.map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
        return String(hex.prefix(32)) + ".ics"
    }

    private static func feedSource(_ feed: EventSource, _ series: EventSeries) -> EventSource {
        EventSource(
            id: EventID(rawValue: "\(feed.calendarID)/\(feedResourceName(uid: series.master.uid ?? ""))"),
            calendarID: feed.calendarID,
            calendarName: feed.calendarName
        )
    }

    // MARK: Entry points

    /// Every occurrence in one resource that overlaps the range.
    public static func expand(
        _ ics: String,
        source: EventSource,
        range: Range<Date>,
        format: EventFormat,
        text: String? = nil
    ) -> ExpandedEvents {
        var result = ExpandedEvents()
        guard let document = CalendarDocument.forReading(ics, onUnreadable: { result.unreadable.append($0) })
        else {
            result.unreadable.append(RawCalendarText.title(of: ics))
            return result
        }
        let series = document.series { result.unreadable.append($0) }
        Reader(document: document, format: format).expand(
            series, source: { _ in source }, from: milliseconds(range.lowerBound),
            to: milliseconds(range.upperBound),
            text: text, feedOwner: nil, into: &result)
        return result
    }

    /// Every occurrence in a subscribed calendar's feed that overlaps the range, or nil when the
    /// feed as a whole is not readable iCalendar. `source.id` is ignored: each event gets an id made
    /// from its UID.
    public static func expandFeed(
        _ ics: String,
        source: EventSource,
        range: Range<Date>,
        format: EventFormat,
        text: String? = nil
    ) -> ExpandedEvents? {
        var result = ExpandedEvents()
        guard let document = CalendarDocument.forReading(ics, onUnreadable: { result.unreadable.append($0) })
        else {
            return nil
        }
        let series = document.series { result.unreadable.append($0) }
        Reader(document: document, format: format).expand(
            series, source: { feedSource(source, $0) }, from: milliseconds(range.lowerBound),
            to: milliseconds(range.upperBound), text: text, feedOwner: inferFeedOwner(document), into: &result
        )
        return result
    }

    /// The feed owner's address, if it can be inferred, for reading one event of a feed.
    public static func feedOwner(of ics: String) -> String? {
        CalendarDocument.forReading(ics).flatMap(inferFeedOwner)
    }

    /// One event from a resource. With `recurrenceID` (as a summary gives it), that occurrence;
    /// without it, the series itself (its first occurrence and its rule), or the only event. Nil
    /// when there is no such event or it cannot be read.
    public static func find(
        _ ics: String,
        source: EventSource,
        recurrenceID: String?,
        format: EventFormat
    ) -> EventDetail? {
        guard let document = CalendarDocument.forReading(ics) else { return nil }
        let reader = Reader(document: document, format: format)
        guard let (occurrence, series) = try? reader.locate(document.series(), recurrenceID: recurrenceID)
        else {
            return nil
        }
        return try? reader.detail(occurrence, series, source)
    }

    /// One event from a subscribed calendar's feed, by the id ``expandFeed(_:source:range:format:text:)``
    /// gave it.
    public static func findInFeed(
        _ ics: String,
        source: EventSource,
        recurrenceID: String?,
        format: EventFormat
    ) -> EventDetail? {
        guard let document = CalendarDocument.forReading(ics) else { return nil }
        let reader = Reader(document: document, format: format)
        let matching = document.series().filter { feedSource(source, $0).id == source.id }
        guard let (occurrence, series) = try? reader.locate(matching, recurrenceID: recurrenceID) else {
            return nil
        }
        return try? reader.detail(occurrence, series, source)
    }

    /// The attachments of one event as ``find(_:source:recurrenceID:format:)`` picks it, with what
    /// it takes to read them. `feed` is set for an event of a subscribed calendar.
    static func attachments(
        _ ics: String,
        recurrenceID: String?,
        format: EventFormat,
        feed: EventSource? = nil
    ) -> [AttachmentData]? {
        guard let document = CalendarDocument.forReading(ics) else { return nil }
        var all = document.series()
        if let feed { all = all.filter { feedSource(feed, $0).id == feed.id } }
        let reader = Reader(document: document, format: format)
        guard let (occurrence, _) = try? reader.locate(all, recurrenceID: recurrenceID) else { return nil }
        return attachments(occurrence.event.component)
    }
}
