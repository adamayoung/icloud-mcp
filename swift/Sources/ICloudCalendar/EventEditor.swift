import ContentLineKit
import Foundation
import ICalRecurrence
import ICloudCore

/// A change the caller asked for that can't be made. The message is safe to show.
struct CalendarEditError: Error, Equatable {
    var message: String
    /// The caller named an occurrence the event doesn't have, so the message is followed by where
    /// to find the ones it has.
    var noSuchOccurrence = false

    init(_ message: String) {
        self.message = message
    }

    static func noOccurrence(_ wanted: String) -> CalendarEditError {
        var error = CalendarEditError("The event has no occurrence \(wanted).")
        error.noSuchOccurrence = true
        return error
    }
}

/// What the caller can set on an event: nil and `.keep` leave a field as it is.
struct EventFields: Sendable, Equatable {
    var title: String?
    var start: String?
    var end: String?
    var allDay: Bool?
    var timeZone: String?
    var location: Change<String> = .keep
    var description: Change<String> = .keep
    var availability: EventAvailability?
    var alarmMinutesBefore: [Int]?
    var recurrenceRule: Change<String> = .keep
}

/// Builds and edits iCalendar resources for calendar writes. A port of `edit.ts`: everything here is
/// pure. It turns the current `.ics` text plus the caller's changes into the new `.ics` text, which
/// is only sent from a confirmed commit.
enum EventEditor {
    struct CreateOptions {
        var uid: String
        var now: Date
        var defaultZone: String
        /// PRODID of the calendar, such as `-//icloud-mcp//1.0.0//EN`.
        var productID: String
    }

    struct UpdateOptions {
        var recurrenceID: String?
        /// Zone floating recurrence ids are read in, as the read tools did when listing.
        var floatingZone: String
        /// Zone (IANA) for times when neither the caller nor the event names one. A floating event's
        /// current wall-clock times are read in it too, so the times the caller doesn't change keep
        /// their wall clock.
        var defaultZone: String
        /// The event (or occurrence) as it is now, from ``EventReader/find(_:source:recurrenceID:format:)``.
        var current: EventDetail
        var now: Date
    }

    struct Updated: Equatable {
        var ics: String
        /// For a series change: occurrences that keep their own title, location and so on.
        var keptOccurrences: [KeptOccurrence]
    }

    // MARK: Rules

    private static let allowedFrequencies: Set<ICalRecurrenceRule.Frequency> = [
        .daily, .weekly, .monthly, .yearly,
    ]

    /// Parses a caller's RRULE, e.g. `FREQ=WEEKLY;BYDAY=MO`. Only daily and slower rules.
    static func parseRecurrenceRule(_ rule: String) throws -> ICalRecurrenceRule {
        var value = Values.trim(rule)
        if value.utf16.count >= 6, value.prefix(6).lowercased() == "rrule:" {
            value = String(value.dropFirst(6))
        }
        let invalid = CalendarEditError(
            "recurrenceRule must be an iCalendar RRULE such as FREQ=WEEKLY;BYDAY=MO, not \"\(rule)\"")
        let allowed = value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
                    || "=;,+-".unicodeScalars.contains(scalar))
        }
        guard !value.isEmpty, allowed, let recur = try? ICalRecurrenceRule(icalendar: value) else {
            throw invalid
        }
        guard let frequency = recur.frequency, allowedFrequencies.contains(frequency) else {
            throw CalendarEditError("recurrenceRule must repeat DAILY, WEEKLY, MONTHLY or YEARLY")
        }
        return recur
    }

    // MARK: Times

    struct DateParts: Equatable {
        var year: Int
        var month: Int
        var day: Int

        init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        init(_ time: ICalTime) {
            self.init(year: time.year, month: time.month, day: time.day)
        }

        /// Days since 1 January 1970.
        var dayNumber: Int {
            ZoneClock.utcMilliseconds(WallClock(year: year, month: month, day: day)) / dayMilliseconds
        }

        func adding(days: Int) -> DateParts {
            let w = EventEditor.utc((dayNumber + days) * dayMilliseconds)
            return DateParts(year: w.year, month: w.month, day: w.day)
        }
    }

    /// New start and end for an event: dates for all-day, instants plus a zone otherwise.
    enum Times: Equatable {
        case allDay(start: DateParts, end: DateParts)
        case timed(zone: String, start: Int, end: Int)

        var isAllDay: Bool {
            if case .allDay = self { true } else { false }
        }
    }

    private static let hourMilliseconds = 60 * 60 * 1000
    private static let dayMilliseconds = 24 * hourMilliseconds
    private static let daySeconds = 24 * 60 * 60

    private static func utc(_ epoch: Int) -> WallClock {
        (try? ZoneClock.wallClock(at: epoch, in: "UTC")) ?? WallClock(year: 1970, month: 1, day: 1)
    }

    /// Whether the trimmed text looks like `YYYY-MM-DD`.
    private static func dateDigits(_ value: String) -> [Int]? {
        let text = Array(Values.trim(value).utf8)
        guard text.count == 10, text[4] == 0x2D, text[7] == 0x2D else { return nil }
        var numbers: [Int] = []
        for range in [0..<4, 5..<7, 8..<10] {
            var number = 0
            for byte in text[range] {
                guard (0x30...0x39).contains(byte) else { return nil }
                number = number * 10 + Int(byte - 0x30)
            }
            numbers.append(number)
        }
        return numbers
    }

    private static func parseDate(_ value: String) -> DateParts? {
        guard let digits = dateDigits(value) else { return nil }
        let date = DateParts(year: digits[0], month: digits[1], day: digits[2])
        // JavaScript reads years 0 to 99 as 1900 to 1999, so they never match.
        guard date.year > 99, date.month >= 1, date.adding(days: 0) == date else { return nil }
        return date
    }

    private static func instant(_ value: String, in zone: String) -> Int? {
        CalendarTime.instant(value, in: zone).map(EventReader.milliseconds)
    }

    /// The current times of an event, read from its detail. `zone` reads a floating time.
    private static func currentTimes(_ event: EventDetail, zone: String) throws -> Times {
        let time = event.summary.time
        if time.allDay {
            guard let start = parseDate(time.start), let end = parseDate(time.end) else {
                throw CalendarEditError("Could not read the event’s current dates")
            }
            return .allDay(start: start, end: end)
        }
        guard let start = instant(time.start, in: zone), let end = instant(time.end, in: zone) else {
            throw CalendarEditError("Could not read the event’s current times")
        }
        return .timed(zone: zone, start: start, end: end)
    }

    /// Works out an event's new times from the caller's fields and, when updating, its current
    /// times. A missing end keeps the current length (one day or one hour for a new event).
    private static func resolveTimes(
        _ fields: EventFields, current: (times: Times, zone: String?)?, defaultZone: String
    ) throws -> Times {
        let currentAllDay = current?.times.isAllDay
        let allDay =
            fields.allDay
            ?? (fields.start.map { dateDigits($0) != nil } == true
                ? currentAllDay ?? true : currentAllDay ?? false)
        if let currentAllDay, allDay != currentAllDay, fields.start == nil {
            throw CalendarEditError("Pass start (and end) when switching between all-day and timed")
        }

        if allDay {
            let dateError = CalendarEditError(
                "All-day events take dates (YYYY-MM-DD) for start and end; end is the day after the last day")
            var now: (start: DateParts, end: DateParts)?
            if case .allDay(let start, let end)? = current?.times { now = (start, end) }
            guard let start = fields.start.map(parseDate) ?? now?.start else { throw dateError }
            let end: DateParts?
            if let given = fields.end {
                end = parseDate(given)
            } else {
                end = start.adding(days: now.map { $0.end.dayNumber - $0.start.dayNumber } ?? 1)
            }
            guard let end else { throw dateError }
            if end.dayNumber <= start.dayNumber {
                throw CalendarEditError("end must be after start (for all-day events, the day after)")
            }
            return .allDay(start: start, end: end)
        }

        let zone = fields.timeZone ?? current?.zone ?? defaultZone
        var now: (start: Int, end: Int)?
        if case .timed(_, let start, let end)? = current?.times { now = (start, end) }
        let timeError = CalendarEditError(
            "start and end must be ISO 8601 date-times such as 2026-12-03T09:00 (read in timeZone), "
                + "optionally with Z or an offset")
        guard let start = fields.start.map({ instant($0, in: zone) }) ?? now?.start else { throw timeError }
        let end: Int?
        if let given = fields.end {
            end = instant(given, in: zone)
        } else {
            end = start + (now.map { $0.end - $0.start } ?? hourMilliseconds)
        }
        guard let end else { throw timeError }
        if end <= start { throw CalendarEditError("end must be after start") }
        return .timed(zone: zone, start: start, end: end)
    }

    private static func dateTime(_ epoch: Int, _ zone: String) throws -> ICalTime {
        let w = try ZoneClock.wallClock(at: epoch, in: zone)
        return ICalTime(
            year: w.year, month: w.month, day: w.day, hour: w.hour, minute: w.minute, second: w.second,
            zone: zone == "UTC" ? .utc : .floating)
    }

    private static func dateValue(_ date: DateParts) -> ICalTime {
        ICalTime(year: date.year, month: date.month, day: date.day)
    }

    private static func isUTC(_ time: ICalTime) -> Bool {
        time.zone.tzid == "UTC" || time.zone.tzid == "Z"
    }

    private static func isDefined(_ zone: ICalZone) -> Bool {
        if case .defined = zone { true } else { false }
    }

    /// Replaces a date or date-time property, with TZID when the time is in a named zone. A UTC
    /// time never gets one: `TZID=...:...Z` is invalid.
    private static func setTime(_ component: EditComponent, _ name: String, _ time: ICalTime, tzid: String?) {
        component.removeProperties(named: name)
        addTime(component, name, time, tzid: tzid)
    }

    /// Adds one more date or date-time property, as `setTime` writes it.
    private static func addTime(_ component: EditComponent, _ name: String, _ time: ICalTime, tzid: String?) {
        var raw = ICalProperty(name: name, type: "date-time", values: [])
        if let tzid, !time.isDate, !isUTC(time) { raw.setParameter("tzid", tzid) }
        component.add(raw).set(time)
    }

    /// Makes sure `calendar` has a VTIMEZONE for `zone`. `serialize` puts it ahead of the events.
    private static func ensureTimeZone(_ calendar: EditComponent, _ zone: String, fromYear: Int, toYear: Int)
        throws
    {
        let exists = calendar.components(named: "vtimezone").contains {
            $0.property("tzid")?.raw.values.first?.text == zone
        }
        if exists { return }
        let text =
            ["BEGIN:VCALENDAR"] + (try VTimeZoneBuilder.lines(zone, fromYear: fromYear, toYear: toYear))
            + ["END:VCALENDAR"]
        let parsed = try ICalComponent.parse(text.joined(separator: "\r\n"))
        if let vtimezone = parsed.first?.components(named: "vtimezone").first {
            calendar.add(EditComponent(vtimezone))
        }
    }

    /// How many years ahead a new zone's VTIMEZONE must cover for a recurring event.
    private static let recurringYears = 10

    private static func writeTimes(
        _ calendar: EditComponent, _ component: EditComponent, _ times: Times, recurring: Bool
    ) throws {
        component.removeProperties(named: "duration")
        switch times {
        case .allDay(let start, let end):
            setTime(component, "dtstart", dateValue(start), tzid: nil)
            setTime(component, "dtend", dateValue(end), tzid: nil)
        case .timed(let zone, let start, let end):
            let tzid = zone == "UTC" ? nil : zone
            if let tzid {
                try ensureTimeZone(
                    calendar, tzid, fromYear: utc(start).year,
                    toYear: utc(end).year + (recurring ? recurringYears : 0))
            }
            setTime(component, "dtstart", try dateTime(start, zone), tzid: tzid)
            setTime(component, "dtend", try dateTime(end, zone), tzid: tzid)
        }
    }

    /// The calendar as iCalendar text, time zones first as clients expect.
    private static func serialize(_ calendar: EditComponent) -> String {
        var root = calendar.snapshot
        root.components =
            root.components.filter { $0.name == "vtimezone" }
            + root.components.filter { $0.name != "vtimezone" }
        return root.serialized()
    }

    // MARK: Other fields

    private static func setText(_ component: EditComponent, _ name: String, _ value: String?) {
        component.removeProperties(named: name)
        if let value, !value.isEmpty { component.addText(name, value) }
    }

    private static func setAlarms(_ component: EditComponent, _ minutesBefore: [Int]) {
        component.removeComponents(named: "valarm")
        for minutes in Set(minutesBefore).sorted() {
            let alarm = EditComponent(name: "valarm")
            alarm.addText("action", "DISPLAY")
            alarm.addText("description", "Reminder")
            alarm.add(
                ICalProperty(
                    name: "trigger", type: "duration",
                    values: [.text(ICalDuration(seconds: -minutes * 60).description)]))
            component.add(alarm)
        }
    }

    private static func applyFields(_ component: EditComponent, _ fields: EventFields) {
        if let title = fields.title { setText(component, "summary", title) }
        if fields.location != .keep {
            setText(component, "location", fields.location.applied(to: nil))
            // Apple keeps a map pin next to LOCATION; a stale one would show the old place.
            component.removeProperties(named: "x-apple-structured-location")
        }
        if fields.description != .keep {
            setText(component, "description", fields.description.applied(to: nil))
        }
        if let availability = fields.availability {
            component.removeProperties(named: "transp")
            component.addText("transp", availability == .free ? "TRANSPARENT" : "OPAQUE")
        }
        if let alarms = fields.alarmMinutesBefore { setAlarms(component, alarms) }
    }

    private static func utcTime(_ now: Date) -> ICalTime {
        let w = utc(EventReader.milliseconds(now))
        return ICalTime(
            year: w.year, month: w.month, day: w.day, hour: w.hour, minute: w.minute, second: w.second,
            zone: .utc)
    }

    /// DTSTAMP and LAST-MODIFIED now, and SEQUENCE up by one so attendees' copies update.
    private static func stamp(_ component: EditComponent, _ now: Date) {
        let value = ICalValue.text(utcTime(now).description)
        component.update("dtstamp", type: "date-time", value: value)
        component.update("last-modified", type: "date-time", value: value)
        bumpSequence(component)
    }

    private static func bumpSequence(_ component: EditComponent) {
        var sequence = 0.0
        if let property = component.property("sequence") {
            switch property.raw.values.first {
            case .number(let number): sequence = number
            case .text(let text):
                let trimmed = Values.trim(text)
                sequence = trimmed.isEmpty ? 0 : Double(trimmed) ?? .nan
            case .boolean(let flag): sequence = flag ? 1 : 0
            default: sequence = 0
            }
        }
        let next = sequence.isFinite ? sequence + 1 : 1
        if let property = component.property("sequence") {
            property.raw.values = [.number(next)]
        } else {
            component.add(ICalProperty(name: "sequence", type: "integer", values: [.number(next)]))
        }
    }

    // MARK: Creating

    /// A new VCALENDAR holding one VEVENT. `fields` must have a title and a start.
    static func newEvent(_ fields: EventFields, options: CreateOptions) throws -> String {
        var recur: ICalRecurrenceRule?
        if case .set(let rule) = fields.recurrenceRule { recur = try parseRecurrenceRule(rule) }
        let times = try resolveTimes(fields, current: nil, defaultZone: options.defaultZone)

        let calendar = EditComponent(name: "vcalendar")
        calendar.addText("version", "2.0")
        calendar.addText("prodid", options.productID)
        calendar.addText("calscale", "GREGORIAN")
        let event = calendar.add(EditComponent(name: "vevent"))
        event.addText("uid", options.uid)
        let now = ICalValue.text(utcTime(options.now).description)
        for name in ["dtstamp", "created", "last-modified"] {
            event.add(ICalProperty(name: name, type: "date-time", values: [now]))
        }
        event.add(ICalProperty(name: "sequence", type: "integer", values: [.number(0)]))
        try writeTimes(calendar, event, times, recurring: recur != nil)
        var applied = fields
        applied.availability = fields.availability ?? (times.isAllDay ? .free : .busy)
        applyFields(event, applied)
        if let recur { event.add(ICalProperty(name: "rrule", type: "recur", values: [])).set(recur) }
        if let start = try event.time("dtstart") {
            var zone = options.defaultZone
            if case .timed(let own, _, _) = times { zone = own }
            try matchUntil(event, start, zone: zone)
        }
        return serialize(calendar)
    }

    // MARK: Finding what to change

    /// One VEVENT in a resource plus what it is.
    private struct Target {
        /// The component to change: the series (master), an override, or a one-off event.
        var component: EditComponent
        var master: EditComponent?
        /// For one occurrence: its original start (RECURRENCE-ID).
        var recurrenceTime: ICalTime?
    }

    private static func isOverride(_ component: EditComponent) -> Bool {
        component.hasProperty("recurrence-id")
    }

    private static func parse(_ ics: String) throws -> EditComponent {
        guard let roots = try? ICalComponent.parse(ics), roots.count == 1, roots[0].name == "vcalendar",
            !roots[0].components(named: "vevent").isEmpty
        else {
            throw CalendarEditError("The event in iCloud is not valid iCalendar, so it can’t be changed")
        }
        return EditComponent(roots[0])
    }

    private static func tzid(of component: EditComponent, _ name: String) -> String? {
        component.property(name).flatMap { Values.nonEmptyParameter($0.raw, "tzid") }
    }

    /// The times of a VEVENT for the recurrence engine, as `new ICAL.Event(component)` reads them.
    private static func eventTimes(_ component: EditComponent) -> ICalEventTimes {
        func timeField(_ name: String) -> ICalField<ICalTime> {
            guard let property = component.property(name) else { return .absent }
            return ICalField {
                guard let time = try property.times().first else { throw CalendarReadError.unreadable }
                return time
            }
        }
        func dates(_ name: String) -> ICalField<[ICalExtraDate]> {
            let properties = component.properties(named: name)
            if properties.isEmpty { return .absent }
            return ICalField {
                try properties.flatMap { property -> [ICalExtraDate] in
                    if property.raw.type == "period" {
                        let zone = component.zone(tzid: Values.parameter(property.raw, "tzid"))
                        return try property.raw.valueTexts.map {
                            .period(try ICalPeriod(icalendar: $0, zone: zone))
                        }
                    }
                    guard property.isTime else { throw CalendarReadError.unreadable }
                    return try property.times().map { .time($0) }
                }
            }
        }
        let duration: ICalField<ICalDuration>
        if let property = component.property("duration") {
            duration = ICalField {
                guard property.raw.type == "duration", let text = property.raw.values.first?.text else {
                    throw CalendarReadError.unreadable
                }
                return try ICalDuration(icalendar: text)
            }
        } else {
            duration = .absent
        }
        let rules = component.properties(named: "rrule")
        return ICalEventTimes(
            start: timeField("dtstart"),
            end: timeField("dtend"),
            duration: duration,
            recurrenceID: timeField("recurrence-id"),
            modifiesFuture: component.property("recurrence-id").flatMap { Values.parameter($0.raw, "range") }
                == "THISANDFUTURE",
            rules: rules.isEmpty
                ? .absent : ICalField { try rules.map { try CalendarDocument.rule($0.raw) } },
            extraDates: dates("rdate"),
            excludedDates: dates("exdate")
        )
    }

    /// How a series writes its times: DTSTART's value type, zone and TZID.
    private struct SeriesClock {
        var isDate: Bool
        var tzid: String?
        var zone: ICalZone
    }

    private static func clock(of series: EditComponent) throws -> SeriesClock? {
        guard let start = try series.time("dtstart") else { return nil }
        return SeriesClock(isDate: start.isDate, tzid: tzid(of: series, "dtstart"), zone: start.zone)
    }

    private static func wall(_ time: ICalTime) -> WallClock {
        WallClock(
            year: time.year, month: time.month, day: time.day, hour: time.hour, minute: time.minute,
            second: time.second)
    }

    /// `time` (written with `tzid`) as the series writes its own times. Clients may store a
    /// RECURRENCE-ID, EXDATE or RDATE in UTC or another zone. Left as is when it can't be converted.
    private static func onSeriesClock(_ time: ICalTime, tzid: String?, _ clock: SeriesClock?) throws
        -> ICalTime
    {
        guard let clock, !time.isDate else { return time }
        if clock.isDate { return dateValue(DateParts(time)) }
        let seriesUTC = clock.zone.tzid == "UTC" || clock.zone.tzid == "Z"
        if isUTC(time) ? seriesUTC : tzid == clock.tzid { return time }

        let epoch: Int
        if isUTC(time) || isDefined(time.zone) {
            epoch = try time.unixTime() * 1000
        } else if let tzid, ZoneClock.isValidTimeZone(tzid) {
            epoch = try ZoneClock.epoch(of: wall(time), in: tzid)
        } else {
            return time
        }
        if seriesUTC { return try dateTime(epoch, "UTC") }
        guard let seriesZone = clock.tzid else { return time }
        if ZoneClock.isValidTimeZone(seriesZone) { return try dateTime(epoch, seriesZone) }
        return isDefined(clock.zone) ? try dateTime(epoch, "UTC").converted(to: clock.zone) : time
    }

    /// A copy of the master as an override for the occurrence at `time`.
    private static func override(for master: EditComponent, at time: ICalTime) throws -> EditComponent {
        guard let parsed = try? ICalComponent.parse(master.snapshot.serialized()).first else {
            throw CalendarReadError.unreadable
        }
        let copy = EditComponent(parsed)
        for name in ["rrule", "rdate", "exdate", "recurrence-id", "duration", "dtend"] {
            copy.removeProperties(named: name)
        }
        let zone = tzid(of: master, "dtstart")
        let occurrence = try ICalSeries(master: eventTimes(master)).details(for: time)
        setTime(copy, "recurrence-id", time, tzid: zone)
        setTime(copy, "dtstart", occurrence.start, tzid: zone)
        // ical.js works the end out in DTSTART's zone, whatever zone the series' DTEND is in.
        setTime(copy, "dtend", occurrence.end, tzid: zone)
        return copy
    }

    /// Epoch milliseconds for a time; floating times and dates are read in `floatingZone`.
    private static func epoch(
        _ time: ICalTime, in calendar: EditComponent, fallback: String?, floatingZone: String
    ) throws -> Int {
        if time.isDate { return try ZoneClock.epoch(of: wall(time), in: floatingZone) }
        if isUTC(time) || calendar.hasZoneRules(time) { return try time.unixTime() * 1000 }
        var zone: String?
        let own = time.zone.tzid
        if !own.isEmpty, own != "floating", ZoneClock.isValidTimeZone(own) {
            zone = own
        } else if let fallback, ZoneClock.isValidTimeZone(fallback) {
            zone = fallback
        }
        return try ZoneClock.epoch(of: wall(time), in: zone ?? floatingZone)
    }

    /// `recurrenceId` as the read tools show it: a date for all-day series, else a UTC instant.
    private static func recurrenceID(
        _ time: ICalTime, in calendar: EditComponent, fallback: String?, floatingZone: String
    ) throws -> String {
        if time.isDate { return ZoneClock.formatDate(year: time.year, month: time.month, day: time.day) }
        return ZoneClock.formatUTC(
            try epoch(time, in: calendar, fallback: fallback, floatingZone: floatingZone))
    }

    /// Finds the series or the one occurrence (by the `recurrenceId` the read tools return) to
    /// change. With `createOverride`, an occurrence that isn't overridden yet gets an override
    /// copied from the master, added to the calendar.
    private static func locate(
        _ calendar: EditComponent, recurrenceID wanted: String?, floatingZone: String, createOverride: Bool
    ) throws -> Target {
        let events = calendar.components(named: "vevent")
        let master = events.first { !isOverride($0) }
        guard let wanted else {
            guard let component = master ?? events.first else {
                throw CalendarEditError("The event has no VEVENT")
            }
            return Target(component: component, master: master, recurrenceTime: nil)
        }

        let fallback = master.flatMap { tzid(of: $0, "dtstart") }
        for override in events.filter(isOverride) {
            guard let time = try override.time("recurrence-id") else { continue }
            let zone = fallback ?? tzid(of: override, "dtstart")
            if try recurrenceID(time, in: calendar, fallback: zone, floatingZone: floatingZone) == wanted {
                return Target(component: override, master: master, recurrenceTime: time)
            }
        }

        if let master, master.hasProperty("rrule") || master.hasProperty("rdate") {
            guard master.hasProperty("dtstart") else { throw CalendarReadError.unreadable }
            let iterator = try ICalSeries(master: eventTimes(master)).iterator()
            for _ in 0..<EventReader.maxRecurrenceSteps {
                guard let next = try iterator.next() else { break }
                let formatted = try recurrenceID(
                    next, in: calendar, fallback: fallback, floatingZone: floatingZone)
                if formatted == wanted {
                    if !createOverride {
                        return Target(component: master, master: master, recurrenceTime: next)
                    }
                    let override = calendar.add(try override(for: master, at: next))
                    return Target(component: override, master: master, recurrenceTime: next)
                }
                if EventReader.jsGreater(formatted, wanted) { break }
            }
        }
        throw CalendarEditError.noOccurrence(wanted)
    }

    // MARK: Updating

    private static func wallSeconds(_ t: ICalTime) -> Int {
        ZoneClock.utcMilliseconds(wall(t)) / 1000
    }

    /// How a change of a series' times moves its other dates.
    private struct SeriesShift {
        /// How the series wrote its times before the change.
        var clock: SeriesClock?
        /// How far the occurrences move, on the wall clock.
        var seconds: Int
        /// Length of an occurrence before and after, in seconds.
        var from: Int
        var to: Int
    }

    /// An event's length in seconds.
    private static func length(of event: EditComponent) throws -> Int {
        let times = eventTimes(event)
        if let duration = try times.duration.value() { return duration.totalSeconds }
        guard let start = try times.start.value() else { throw CalendarReadError.unreadable }
        return try times.endDate().unixTime() - start.unixTime()
    }

    private static func plus(_ time: ICalTime, seconds: Int) -> ICalTime {
        time.adding(ICalDuration(seconds: seconds))
    }

    /// Moves a series' cancelled (EXDATE) and extra (RDATE) dates along with it.
    private static func shiftDates(_ master: EditComponent, _ shift: SeriesShift) throws {
        if shift.seconds == 0 { return }
        for name in ["exdate", "rdate"] {
            for property in master.properties(named: name) {
                let values = try property.times()
                if values.isEmpty { continue }
                let own = Values.parameter(property.raw, "tzid")
                master.remove(property)
                for value in values {
                    let time = plus(try onSeriesClock(value, tzid: own, shift.clock), seconds: shift.seconds)
                    addTime(master, name, time, tzid: shift.clock?.tzid ?? own)
                }
            }
        }
    }

    /// Carries a series' new times to the occurrences changed on their own earlier. One still at
    /// its original time moves with the series, and one still as long as the series was gets the
    /// new length. Returns what the others keep, so the preview can say so.
    private static func shiftOverrides(
        _ calendar: EditComponent, _ shift: SeriesShift, floatingZone: String
    ) throws -> [KeptOccurrence] {
        var kept: [KeptOccurrence] = []
        if shift.seconds == 0, shift.from == shift.to { return kept }
        for override in calendar.components(named: "vevent").filter(isOverride) {
            guard let original = try override.time("recurrence-id"), let start = try override.time("dtstart")
            else {
                continue
            }
            var keeps: [String] = []
            let slot = try onSeriesClock(original, tzid: tzid(of: override, "recurrence-id"), shift.clock)
            let startTzid = tzid(of: override, "dtstart")
            let ownStart = try onSeriesClock(start, tzid: startTzid, shift.clock)
            let sameKind = start.isDate == slot.isDate
            let onSlot = sameKind && wallSeconds(ownStart) == wallSeconds(slot)
            let ownLength = try length(of: override)
            let sameLength = sameKind && ownLength == shift.from

            if shift.seconds != 0, !onSlot { keeps.append("start") }
            if shift.from != shift.to, !sameLength { keeps.append("length") }
            let moves = shift.seconds != 0 && onSlot
            let resizes = shift.from != shift.to && sameLength
            if moves || resizes {
                let newStart = moves ? plus(ownStart, seconds: shift.seconds) : start
                let zone = moves ? shift.clock?.tzid ?? startTzid : startTzid
                override.removeProperties(named: "duration")
                setTime(override, "dtstart", newStart, tzid: zone)
                setTime(
                    override, "dtend", plus(newStart, seconds: resizes ? shift.to : ownLength), tzid: zone)
                bumpSequence(override)
            }
            let newSlot = plus(slot, seconds: shift.seconds)
            if shift.seconds != 0 {
                setTime(
                    override, "recurrence-id", newSlot,
                    tzid: shift.clock?.tzid ?? tzid(of: override, "recurrence-id"))
            }
            if !keeps.isEmpty {
                kept.append(
                    KeptOccurrence(
                        recurrenceID: try recurrenceID(
                            newSlot, in: calendar, fallback: shift.clock?.tzid, floatingZone: floatingZone),
                        keeps: keeps))
            }
        }
        return kept
    }

    // MARK: Moving a repeat rule

    private static let weekdays = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    private static func secondsOfDay(_ t: ICalTime) -> Int {
        t.isDate ? 0 : t.hour * 3600 + t.minute * 60 + t.second
    }

    private static func parts(_ recur: ICalRecurrenceRule, _ name: String) -> [String] {
        if name == "BYDAY" { return recur.days ?? [] }
        return (recur.numbers(name) ?? []).map(String.init)
    }

    /// The rule without its end, to tell whether two rules fall on the same days.
    private static func pattern(of recur: ICalRecurrenceRule) -> String {
        var pattern = recur
        pattern.until = nil
        pattern.count = nil
        return pattern.description.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
            .sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }.joined(separator: ";")
    }

    /// True when the rule itself names its days, rather than taking them from DTSTART.
    private static func namesDays(_ recur: ICalRecurrenceRule) -> Bool {
        !parts(recur, "BYDAY").isEmpty || !parts(recur, "BYMONTHDAY").isEmpty
    }

    /// The rule for a series whose first occurrence moves from `from` to `to`, so that every
    /// occurrence moves with it: a Monday rule moved to a Tuesday start becomes a Tuesday rule.
    /// Where the new days can't be told from the dates alone, asks for the rule instead of guessing.
    private static func movedPattern(
        _ recur: ICalRecurrenceRule, from: ICalTime, to: ICalTime, days: Int
    ) throws -> ICalRecurrenceRule {
        var next = recur
        let ask = CalendarEditError(
            "This series repeats on \(recur.description), and it isn’t clear which days it should repeat "
                + "on after that move. Pass recurrenceRule too: the same rule to keep its days, or a new one."
        )
        let fixesTime = ["BYHOUR", "BYMINUTE", "BYSECOND"].contains { !parts(recur, $0).isEmpty }
        if fixesTime, from.isDate != to.isDate || secondsOfDay(from) != secondsOfDay(to) { throw ask }
        if days == 0 { return next }

        let byDay = parts(recur, "BYDAY")
        let byMonthDay = parts(recur, "BYMONTHDAY")
        let byMonth = parts(recur, "BYMONTH")
        if ["BYSETPOS", "BYYEARDAY", "BYWEEKNO"].contains(where: { !parts(recur, $0).isEmpty }) { throw ask }

        if recur.frequency == .weekly || recur.frequency == .daily {
            if !byMonthDay.isEmpty || !byMonth.isEmpty { throw ask }
            let turn = ((days % 7) + 7) % 7
            if byDay.isEmpty || turn == 0 { return next }
            let moved = try byDay.map { day -> String in
                guard let index = weekdays.firstIndex(of: day) else { throw ask }
                return weekdays[(index + turn) % 7]
            }
            if moved.allSatisfy(byDay.contains) { return next }
            // Monday, Wednesday and Friday, now starting on a Wednesday: a move, or just a later start?
            if byDay.contains(weekdays[to.dayOfWeek - 1]) { throw ask }
            next.setPart("BYDAY", .days(moved))
            // With INTERVAL, which days share a week matters, so the week turns with them.
            if recur.interval > 1, byDay.count > 1 {
                next.weekStart = ((recur.weekStart - 1 + turn) % 7) + 1
            }
            return next
        }

        if !byDay.isEmpty { throw ask }
        if !byMonthDay.isEmpty {
            if byMonthDay.count > 1 || byMonthDay[0] != String(from.day) { throw ask }
            next.setPart("BYMONTHDAY", .numbers([to.day]))
        }
        if !byMonth.isEmpty, from.month != to.month {
            if recur.frequency != .yearly || byMonth.count > 1 || byMonth[0] != String(from.month) {
                throw ask
            }
            next.setPart("BYMONTH", .numbers([to.month]))
        }
        return next
    }

    /// UNTIL for a moved series, so it ends on the same occurrence as before. It is read on the old
    /// wall clock and moves by whole days, and to a later time of day only when the last occurrence
    /// would otherwise fall after it.
    private static func movedUntil(
        _ until: ICalTime, from: ICalTime, to: ICalTime, days: Int, clock: SeriesClock?, oldZone: String,
        newZone: String?
    ) throws -> ICalTime {
        let old: ICalTime
        if until.isDate {
            old = until
        } else if let clock, clock.tzid != nil {
            old = try onSeriesClock(until, tzid: nil, clock)
        } else if isUTC(until), clock?.zone.tzid != "UTC" {
            old = try dateTime(until.unixTime() * 1000, oldZone)
        } else {
            old = until
        }
        let endOfDay = daySeconds - 1
        var time = old.isDate ? endOfDay : secondsOfDay(old)
        var shift = days
        if time >= secondsOfDay(from) {
            time = max(time, secondsOfDay(to))
        } else if to.isDate || time >= secondsOfDay(to) {
            // The old last day had no occurrence, and at the new time it would.
            shift -= 1
            time = endOfDay
        }
        let day = DateParts(old).adding(days: shift)
        guard !to.isDate, let newZone else { return dateValue(day) }
        let wall = WallClock(
            year: day.year, month: day.month, day: day.day, hour: time / 3600, minute: time / 60 % 60,
            second: time % 60)
        return try dateTime(ZoneClock.epoch(of: wall, in: newZone), "UTC")
    }

    /// Whether adding the same number of days to each date matches how a monthly or yearly rule
    /// moves. Months differ in length and weekdays fall differently, so only a move between days
    /// 1 to 28 of one month does.
    private static func movesEvenly(_ recur: ICalRecurrenceRule, from: ICalTime, to: ICalTime) -> Bool {
        if recur.frequency == .daily || recur.frequency == .weekly { return true }
        return parts(recur, "BYDAY").isEmpty && from.year == to.year && from.month == to.month
            && from.day <= 28
            && to.day <= 28
    }

    /// The resource with the caller's changes applied to the series or one occurrence.
    static func updated(_ ics: String, _ fields: EventFields, options: UpdateOptions) throws -> Updated {
        let calendar = try parse(ics)
        let target = try locate(
            calendar, recurrenceID: options.recurrenceID, floatingZone: options.floatingZone,
            createOverride: true)
        let component = target.component
        let isSeries = target.recurrenceTime == nil && component === target.master
        let recurring = isSeries && (component.hasProperty("rrule") || component.hasProperty("rdate"))

        if fields.recurrenceRule != .keep, target.recurrenceTime != nil {
            throw CalendarEditError(
                "recurrenceRule can only be changed on the whole series: leave out recurrenceId")
        }

        let timesChange =
            fields.start != nil || fields.end != nil || fields.allDay != nil || fields.timeZone != nil
        var keptTimes: [KeptOccurrence] = []
        if timesChange {
            let current = options.current.summary.time
            // A zone named only by its own VTIMEZONE (e.g. "Tokyo Standard Time") reads as an offset
            // with no zone name, so a kept start or end would be rewritten in the default zone.
            if !current.allDay, current.timeZone == nil, let ownTzid = tzid(of: component, "dtstart"),
                fields.start == nil || fields.end == nil
            {
                throw CalendarEditError(
                    "This event’s time zone (\(ownTzid)) isn’t one this server can convert, so change its "
                        + "times by giving both start and end.")
            }
            // Read and write the times the caller keeps in the same zone, so they don't move.
            let currentZone = current.timeZone ?? options.defaultZone
            let times = try resolveTimes(
                fields,
                current: (
                    try currentTimes(options.current, zone: currentZone), current.allDay ? nil : currentZone
                ),
                defaultZone: options.defaultZone)
            let oldStart = try component.time("dtstart")
            let clock = try clock(of: component)
            let oldLength = try length(of: component)
            // Clearing the rule drops all of these, so nothing has to follow.
            let hasExceptions =
                recurring && fields.recurrenceRule != .clear
                && (component.hasProperty("exdate") || component.hasProperty("rdate")
                    || calendar.components(named: "vevent").contains(where: isOverride))
            // A floating series becomes zoned when retimed, which its floating exceptions can't follow.
            var sameKind = times.isAllDay == current.allDay
            if sameKind, case .timed(let zone, _, _) = times { sameKind = current.timeZone == zone }
            if hasExceptions, !sameKind {
                throw CalendarEditError(
                    "This series has changed, cancelled or extra occurrences, so its time zone or all-day setting "
                        + "can’t be changed. Change single occurrences with recurrenceId instead.")
            }
            var setsRule = false
            if case .set = fields.recurrenceRule { setsRule = true }
            try writeTimes(calendar, component, times, recurring: recurring || setsRule)
            let newStart = try component.time("dtstart")
            if recurring, fields.recurrenceRule != .clear, let oldStart, let newStart {
                let days = DateParts(newStart).dayNumber - DateParts(oldStart).dayNumber
                var rules: [(property: EditProperty, recur: ICalRecurrenceRule)] = []
                for property in component.properties(named: "rrule") {
                    if let recur = try property.rule() { rules.append((property, recur)) }
                }
                var given: ICalRecurrenceRule?
                if case .set(let rule) = fields.recurrenceRule { given = try parseRecurrenceRule(rule) }
                if given == nil {
                    for (property, recur) in rules {
                        var next = try movedPattern(recur, from: oldStart, to: newStart, days: days)
                        if let until = recur.until {
                            var zone: String?
                            if case .timed(let own, _, _) = times { zone = own }
                            next.until = try movedUntil(
                                until, from: oldStart, to: newStart, days: days, clock: clock,
                                oldZone: currentZone,
                                newZone: zone)
                        }
                        if next.description != recur.description { property.set(next) }
                    }
                }
                if hasExceptions {
                    // The caller kept a rule that names its days: only the time of day moves.
                    var keepsDays = false
                    if let given, namesDays(given) {
                        keepsDays = rules.contains { pattern(of: $0.recur) == pattern(of: given) }
                    }
                    if days != 0, !keepsDays,
                        !rules.allSatisfy({
                            movesEvenly($0.recur, from: oldStart, to: newStart)
                                && movesEvenly(given ?? $0.recur, from: oldStart, to: newStart)
                        })
                    {
                        throw CalendarEditError(
                            "This series has changed, cancelled or extra occurrences that can’t be matched to "
                                + "its new days, so it can’t be moved to that date. Change its time only, or change "
                                + "single occurrences with recurrenceId instead.")
                    }
                    let shift = SeriesShift(
                        clock: clock,
                        seconds: keepsDays
                            ? secondsOfDay(newStart) - secondsOfDay(oldStart)
                            : wallSeconds(newStart) - wallSeconds(oldStart),
                        from: oldLength, to: try length(of: component))
                    try shiftDates(component, shift)
                    keptTimes = try shiftOverrides(calendar, shift, floatingZone: options.floatingZone)
                }
            }
        }

        let before = isSeries ? component.snapshot : nil
        applyFields(component, fields)
        var keptOccurrences: [KeptOccurrence] = []
        if let before, fields.recurrenceRule != .clear {
            keptOccurrences = mergeKept(
                keptTimes
                    + (try applyToOverrides(
                        calendar, before: before, fields, floatingZone: options.floatingZone)))
        }

        switch fields.recurrenceRule {
        case .keep: break
        case .clear:
            // No longer repeating: drop the exceptions with the rule.
            for name in ["rrule", "rdate", "exdate"] { component.removeProperties(named: name) }
            for override in calendar.components(named: "vevent").filter(isOverride) {
                calendar.remove(override)
            }
        case .set(let rule):
            component.removeProperties(named: "rrule")
            component.add(ICalProperty(name: "rrule", type: "recur", values: [])).set(
                try parseRecurrenceRule(rule))
        }

        if let start = try component.time("dtstart") {
            // Timed to all-day: UNTIL is read in the old zone. All-day to timed: written in the new one.
            let zone: String
            if start.isDate {
                zone = options.current.summary.time.timeZone ?? options.defaultZone
            } else if start.zone.tzid == "UTC" {
                zone = "UTC"
            } else if let own = tzid(of: component, "dtstart"), ZoneClock.isValidTimeZone(own) {
                zone = own
            } else {
                zone = options.defaultZone
            }
            try matchUntil(component, start, zone: zone)
        }

        stamp(component, options.now)
        return Updated(ics: serialize(calendar), keptOccurrences: keptOccurrences)
    }

    /// The series fields a caller can change, with how to compare them between components.
    private typealias SeriesField = (
        name: String, changes: (EventFields) -> Bool, value: (ICalComponent) throws -> String
    )

    private static func seriesFields() -> [SeriesField] {
        [
            ("title", { $0.title != nil }, { text(of: $0, "summary") }),
            ("location", { $0.location != .keep }, { text(of: $0, "location") }),
            ("description", { $0.description != .keep }, { text(of: $0, "description") }),
            (
                "availability", { $0.availability != nil },
                {
                    let value = text(of: $0, "transp").uppercased()
                    return value.isEmpty ? "OPAQUE" : value
                }
            ),
            (
                "alarms", { $0.alarmMinutesBefore != nil },
                {
                    try $0.components(named: "valarm").map { alarm -> String in
                        guard let trigger = alarm.firstProperty("trigger"), let value = trigger.values.first
                        else { return "" }
                        if trigger.type == "duration", let text = value.text {
                            return try ICalDuration(icalendar: text).description
                        }
                        return string(value)
                    }.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }.joined(separator: ",")
                }
            ),
        ]
    }

    /// JavaScript's `String(value)` for what a property can hold.
    private static func string(_ value: ICalValue) -> String {
        switch value {
        case .text(let text): text
        case .number(let number):
            number == number.rounded() && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case .boolean(let flag): flag ? "true" : "false"
        case .list(let parts): parts.map(string).joined(separator: ",")
        }
    }

    private static func text(of component: ICalComponent, _ name: String) -> String {
        component.properties(named: name).map { $0.values.first.map(string) ?? "" }.joined(separator: "\n")
    }

    /// The parts of `fields` named in `names`, by the names of `seriesFields`.
    private static func only(_ names: [String], of fields: EventFields) -> EventFields {
        var follow = EventFields()
        if names.contains("title") { follow.title = fields.title }
        if names.contains("location") { follow.location = fields.location }
        if names.contains("description") { follow.description = fields.description }
        if names.contains("availability") { follow.availability = fields.availability }
        if names.contains("alarms") { follow.alarmMinutesBefore = fields.alarmMinutesBefore }
        return follow
    }

    /// Carries a series change to the occurrences changed on their own earlier, field by field,
    /// where they still had the series' old value. Where one had its own value it keeps it, as
    /// Calendar does, and is returned so the preview can say so.
    private static func applyToOverrides(
        _ calendar: EditComponent, before: ICalComponent, _ fields: EventFields, floatingZone: String
    ) throws -> [KeptOccurrence] {
        let changing = seriesFields().filter { $0.changes(fields) }
        if changing.isEmpty { return [] }
        let fallback = before.firstProperty("dtstart").flatMap { Values.nonEmptyParameter($0, "tzid") }
        var kept: [KeptOccurrence] = []
        for override in calendar.components(named: "vevent").filter(isOverride) {
            var follows: [String] = []
            var keeps: [String] = []
            let own = override.snapshot
            for field in changing {
                if try field.value(own) == field.value(before) {
                    follows.append(field.name)
                } else {
                    keeps.append(field.name)
                }
            }
            if !follows.isEmpty {
                applyFields(override, only(follows, of: fields))
                bumpSequence(override)
            }
            if !keeps.isEmpty, let time = try override.time("recurrence-id") {
                kept.append(
                    KeptOccurrence(
                        recurrenceID: try recurrenceID(
                            time, in: calendar, fallback: fallback, floatingZone: floatingZone),
                        keeps: keeps))
            }
        }
        return kept
    }

    /// One entry per occurrence, in date order.
    private static func mergeKept(_ list: [KeptOccurrence]) -> [KeptOccurrence] {
        var order: [String] = []
        var merged: [String: [String]] = [:]
        for item in list {
            if merged[item.recurrenceID] == nil { order.append(item.recurrenceID) }
            merged[item.recurrenceID, default: []] += item.keeps
        }
        return order.map { KeptOccurrence(recurrenceID: $0, keeps: merged[$0] ?? []) }
            .sorted { $0.recurrenceID < $1.recurrenceID }
    }

    /// RFC 5545: an RRULE's UNTIL has DTSTART's value type, and is in UTC when DTSTART has a zone.
    /// After switching a series between all-day and timed (or a new rule written for the other
    /// kind), converts UNTIL so it still ends the series on the same day.
    private static func matchUntil(_ component: EditComponent, _ start: ICalTime, zone: String) throws {
        for property in component.properties(named: "rrule") {
            guard let recur = try property.rule(), let until = recur.until, until.isDate != start.isDate
            else {
                continue
            }
            var next = recur
            if start.isDate {
                // Timed to all-day: the date the last occurrence fell on, in the series' old zone.
                let epoch =
                    isUTC(until)
                    ? try until.unixTime() * 1000 : try ZoneClock.epoch(of: wall(until), in: zone)
                let w = try ZoneClock.wallClock(at: epoch, in: zone)
                next.until = ICalTime(year: w.year, month: w.month, day: w.day)
            } else {
                // All-day to timed: the end of the last day, in the new zone, as UTC.
                let nextDay = DateParts(until).adding(days: 1)
                let startOfNextDay = try ZoneClock.epoch(
                    of: WallClock(year: nextDay.year, month: nextDay.month, day: nextDay.day), in: zone)
                next.until = try dateTime(startOfNextDay - 1000, "UTC")
            }
            property.set(next)
        }
    }

    // MARK: Deleting one occurrence

    /// The resource without one occurrence: an EXDATE on the series (and its override removed), or
    /// the lone override removed. Nil when nothing would be left, so the whole resource goes.
    static func withoutOccurrence(_ ics: String, recurrenceID: String, floatingZone: String, now: Date) throws
        -> String?
    {
        let calendar = try parse(ics)
        let target = try locate(
            calendar, recurrenceID: recurrenceID, floatingZone: floatingZone, createOverride: false)
        guard let recurrenceTime = target.recurrenceTime else { throw CalendarEditError("Not an occurrence") }

        if target.component !== target.master { calendar.remove(target.component) }
        if let master = target.master, master.hasProperty("rrule") || master.hasProperty("rdate") {
            // An override may name its slot in UTC or another zone; EXDATE is written as DTSTART is.
            let slotTzid =
                target.component === master
                ? tzid(of: master, "dtstart") : tzid(of: target.component, "recurrence-id")
            let slot = try onSeriesClock(recurrenceTime, tzid: slotTzid, try clock(of: master))
            addTime(master, "exdate", slot, tzid: tzid(of: master, "dtstart"))
            stamp(master, now)
        }
        return calendar.components(named: "vevent").isEmpty ? nil : serialize(calendar)
    }

    // MARK: Replying to an invitation

    /// The account owner's ATTENDEE entries in a component.
    private static func myAttendees(_ component: EditComponent, _ me: Set<String>) -> [EditProperty] {
        component.properties(named: "attendee").filter { attendee in
            guard let value = Values.string(attendee.raw) else { return false }
            var address = value
            if address.utf16.count >= 7, address.prefix(7).lowercased() == "mailto:" {
                address = String(address.dropFirst(7))
            }
            return me.contains(Values.trim(address).lowercased())
        }
    }

    /// The resource with the owner's PARTSTAT set to `reply`, on one occurrence (an override is made
    /// if needed) or on the series and every override they're invited to.
    static func replied(
        _ ics: String, _ reply: InvitationReply, recurrenceID: String?, floatingZone: String, me: Set<String>
    ) throws -> String {
        let calendar = try parse(ics)
        let target = try locate(
            calendar, recurrenceID: recurrenceID, floatingZone: floatingZone, createOverride: true)
        let components = recurrenceID == nil ? calendar.components(named: "vevent") : [target.component]
        var found = 0
        for component in components {
            for attendee in myAttendees(component, me) {
                attendee.raw.setParameter("partstat", reply.rawValue.uppercased())
                attendee.raw.removeParameter("rsvp")
                found += 1
            }
        }
        if found == 0 {
            throw CalendarEditError(
                "You are not on this invitation’s attendee list under any of your addresses. If you were "
                    + "invited under another address, pass it in myEmails.")
        }
        return serialize(calendar)
    }
}
