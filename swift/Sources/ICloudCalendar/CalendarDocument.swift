import ContentLineKit
import Foundation
import ICalRecurrence

/// One VEVENT with its times read the way ical.js reads them: lazily, so a bad value only fails
/// when something asks for it.
struct ParsedEvent: Sendable {
    var component: ICalComponent
    var times: ICalEventTimes

    var isRecurring: Bool { times.isRecurring }
    var isRecurrenceException: Bool { component.hasProperty("recurrence-id") }

    /// DTSTART, which every use needs. ical.js gives null for a missing one and fails on first use.
    func start() throws -> ICalTime {
        guard let start = try times.start.value() else { throw CalendarReadError.unreadable }
        return start
    }

    func recurrenceID() throws -> ICalTime? {
        try times.recurrenceID.value()
    }

    /// DTEND, or the start plus DURATION, or by RFC 5545 one day for a date and no length otherwise.
    func end() throws -> ICalTime {
        _ = try start()
        return try times.endDate()
    }

    var uid: String? { component.firstProperty("uid").flatMap(Values.string) }
    var title: String? { Values.nonEmpty(component.firstProperty("summary")) }
}

enum CalendarReadError: Error {
    case unreadable
}

extension ICalField {
    /// The value, nil when the property is missing. Throws when it is there but cannot be read.
    func value() throws -> Value? {
        switch self {
        case .absent: nil
        case .value(let value): value
        case .unreadable: throw CalendarReadError.unreadable
        }
    }
}

/// Reading property values as the TypeScript code does through ical.js.
enum Values {
    /// Value types ical.js turns into objects. Anything else is a string to the TypeScript code.
    private static let objectTypes: Set<String> = [
        "date", "date-time", "duration", "period", "recur", "utc-offset", "binary", "float", "integer",
        "boolean",
    ]

    /// The first value when it is a string.
    static func string(_ property: ICalProperty) -> String? {
        objectTypes.contains(property.type) ? nil : property.values.first?.text
    }

    static func nonEmpty(_ property: ICalProperty?) -> String? {
        guard let text = property.flatMap(string), !text.isEmpty else { return nil }
        return text
    }

    /// A parameter when it has exactly one value, which is when ical.js gives a string.
    static func parameter(_ property: ICalProperty, _ name: String) -> String? {
        guard case .single(let value)? = property.parameters.first(where: { $0.name == name })?.value else {
            return nil
        }
        return value
    }

    static func nonEmptyParameter(_ property: ICalProperty, _ name: String) -> String? {
        guard let value = parameter(property, name), !value.isEmpty else { return nil }
        return value
    }

    /// JavaScript's `String.prototype.trim`.
    static func trim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.isJavaScriptWhitespace }),
            let last = scalars.lastIndex(where: { !$0.isJavaScriptWhitespace })
        else { return "" }
        return String(scalars[first...last])
    }

    /// Text as search compares it: lower case without accents, so "jose" finds "José".
    static func folded(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: continue
            default: out.append(scalar)
            }
        }
        return String(out).lowercased()
    }
}

/// A parsed VCALENDAR with its VTIMEZONEs, which give the times of its events their zones.
struct CalendarDocument: Sendable {
    var root: ICalComponent
    private var zones: [ICalTimeZone] = []
    /// Zones whose VTIMEZONE has a STANDARD or DAYLIGHT part, so the offsets come from the file.
    private var zonesWithRules: Set<ICalTimeZone> = []

    /// Parses one `.ics` resource. Nil if it isn't a single valid VCALENDAR.
    init?(parsing ics: String) {
        guard let roots = try? ICalComponent.parse(ics), roots.count == 1, roots[0].name == "vcalendar" else {
            return nil
        }
        self.init(root: roots[0])
    }

    init(root: ICalComponent) {
        self.root = root
        // ical.js only looks VTIMEZONEs up when the root is a VCALENDAR.
        guard root.name == "vcalendar" else { return }
        for component in root.components(named: "vtimezone") {
            guard let tzid = component.firstProperty("tzid")?.values.first?.text else { continue }
            let zone = Self.zone(tzid, component)
            zones.append(zone)
            if !component.components(named: "standard").isEmpty
                || !component.components(named: "daylight").isEmpty
            {
                zonesWithRules.insert(zone)
            }
        }
    }

    /// Parses a calendar for reading. One bad line makes the parser refuse a whole file, so when it
    /// does, the VEVENTs it can't parse are left out and reported. Never write the result back:
    /// that would delete them.
    static func forReading(_ ics: String, onUnreadable: (String?) -> Void = { _ in }) -> CalendarDocument? {
        if let whole = CalendarDocument(parsing: ics) { return whole }
        var dropped: [String] = []
        let readable = RawCalendarText.replacingEventBlocks(in: ics) { block in
            if (try? ICalComponent.parse(block)) != nil { return true }
            dropped.append(block)
            return false
        }
        guard !dropped.isEmpty, let calendar = CalendarDocument(parsing: readable) else { return nil }
        for block in dropped { onUnreadable(RawCalendarText.title(of: block)) }
        return calendar
    }

    /// Whether the time's zone is defined by a VTIMEZONE with rules in this file.
    func hasZoneRules(_ time: ICalTime) -> Bool {
        if case .defined(let zone) = time.zone { return zonesWithRules.contains(zone) }
        return false
    }

    var events: [ICalComponent] { root.components(named: "vevent") }

    // MARK: Times

    static func zone(_ tzid: String, _ component: ICalComponent) -> ICalTimeZone {
        do {
            var observances: [ICalObservance] = []
            for part in component.components {
                guard let dtstart = part.firstProperty("dtstart"), let to = part.firstProperty("tzoffsetto"),
                    let from = part.firstProperty("tzoffsetfrom")
                else { continue }
                var rule: ICalRecurrenceRule?
                if let rrule = part.firstProperty("rrule") { rule = try Self.rule(rrule) }
                observances.append(
                    ICalObservance(
                        isDaylight: part.name == "daylight",
                        start: try time(dtstart, 0, zone: .floating),
                        offsetFrom: try offset(from),
                        offsetTo: try offset(to),
                        rule: rule,
                        extraDates: try part.properties(named: "rdate").map {
                            try time($0, 0, zone: .floating)
                        }
                    ))
            }
            return ICalTimeZone(tzid: tzid, observances: observances)
        } catch {
            return ICalTimeZone(unreadableWithTZID: tzid)
        }
    }

    private static func offset(_ property: ICalProperty) throws -> Int {
        guard property.type == "utc-offset", let text = property.valueTexts.first else {
            throw CalendarReadError.unreadable
        }
        return try ICalObservance.offsetSeconds(icalendar: text)
    }

    static func rule(_ property: ICalProperty) throws -> ICalRecurrenceRule {
        guard property.type == "recur", let text = property.values.first?.text else {
            throw CalendarReadError.unreadable
        }
        return try ICalRecurrenceRule(icalendar: text)
    }

    /// One value of a DATE or DATE-TIME property. The parser holds it in the form ical.js keeps.
    static func time(_ property: ICalProperty, _ index: Int, zone: ICalZone) throws -> ICalTime {
        guard property.type == "date" || property.type == "date-time", index < property.values.count,
            let text = property.values[index].text
        else { throw CalendarReadError.unreadable }
        return try ICalTime(jcal: text, zone: zone)
    }

    private func zone(of property: ICalProperty) -> ICalZone {
        ICalZone.resolve(tzid: Values.parameter(property, "tzid"), definitions: zones)
    }

    private func timeField(_ component: ICalComponent, _ name: String) -> ICalField<ICalTime> {
        guard let property = component.firstProperty(name) else { return .absent }
        return ICalField { try Self.time(property, 0, zone: zone(of: property)) }
    }

    private func dates(_ component: ICalComponent, _ name: String) -> ICalField<[ICalExtraDate]> {
        let properties = component.properties(named: name)
        if properties.isEmpty { return .absent }
        return ICalField {
            try properties.flatMap { property in
                try property.values.indices.map { index -> ICalExtraDate in
                    if property.type == "period" {
                        return .period(
                            try ICalPeriod(icalendar: property.valueTexts[index], zone: zone(of: property)))
                    }
                    return .time(try Self.time(property, index, zone: zone(of: property)))
                }
            }
        }
    }

    /// The first time-valued property of a component with this name, such as CREATED.
    func time(of component: ICalComponent, _ name: String) -> ICalTime? {
        guard let property = component.firstProperty(name) else { return nil }
        return try? Self.time(property, 0, zone: zone(of: property))
    }

    func event(_ component: ICalComponent) -> ParsedEvent {
        let durationField: ICalField<ICalDuration>
        if let duration = component.firstProperty("duration") {
            durationField = ICalField {
                guard duration.type == "duration", let text = duration.values.first?.text else {
                    throw CalendarReadError.unreadable
                }
                return try ICalDuration(icalendar: text)
            }
        } else {
            durationField = .absent
        }
        let rules = component.properties(named: "rrule")
        let times = ICalEventTimes(
            start: timeField(component, "dtstart"),
            end: timeField(component, "dtend"),
            duration: durationField,
            recurrenceID: timeField(component, "recurrence-id"),
            modifiesFuture: component.firstProperty("recurrence-id").flatMap { Values.parameter($0, "range") }
                == "THISANDFUTURE",
            rules: rules.isEmpty ? .absent : ICalField { try rules.map(Self.rule) },
            extraDates: dates(component, "rdate"),
            excludedDates: dates(component, "exdate")
        )
        return ParsedEvent(component: component, times: times)
    }
}

/// A master event with its overrides, or an override that arrived without its master.
struct EventSeries: Sendable {
    var master: ParsedEvent
    var overrides: [ParsedEvent] = []
    var series: ICalSeries

    init(master: ParsedEvent) {
        self.master = master
        series = ICalSeries(master: master.times)
    }

    mutating func relate(_ override: ParsedEvent) throws {
        try series.relate(override: override.times)
        overrides.append(override)
    }

    /// Without a DTSTART, the engine would start the series in the year 0, as ical.js does.
    func iterator() throws -> ICalSeriesIterator {
        guard master.component.hasProperty("dtstart") else { throw CalendarReadError.unreadable }
        return try series.iterator()
    }

    func occurrence(at time: ICalTime) throws -> Occurrence {
        let details = try series.details(for: time)
        return Occurrence(
            event: details.override.map { overrides[$0] } ?? master,
            start: details.start,
            end: details.end,
            recurrenceID: details.recurrenceID
        )
    }

    /// The override stored for exactly this occurrence, if there is one.
    func override(at time: ICalTime) -> ParsedEvent? {
        series.override(at: time).map { overrides[$0] }
    }
}

struct Occurrence: Sendable {
    var event: ParsedEvent
    var start: ICalTime
    var end: ICalTime
    /// Original start of this occurrence, if it belongs to a series.
    var recurrenceID: ICalTime?
}

extension CalendarDocument {
    /// Every VEVENT grouped into series (a master plus its overrides) by UID. An override whose
    /// RECURRENCE-ID can't be read is reported and left out.
    func series(onUnreadable: (String?) -> Void = { _ in }) -> [EventSeries] {
        var order: [String] = []
        var masters: [String: EventSeries] = [:]
        var exceptions: [ParsedEvent] = []
        for component in events {
            let event = self.event(component)
            if event.isRecurrenceException {
                exceptions.append(event)
            } else {
                let uid = event.uid ?? ""
                if masters[uid] == nil { order.append(uid) }
                masters[uid] = EventSeries(master: event)
            }
        }
        var orphans: [EventSeries] = []
        for exception in exceptions {
            let uid = exception.uid ?? ""
            if masters[uid] != nil {
                do {
                    try masters[uid]?.relate(exception)
                } catch {
                    onUnreadable(exception.title)
                }
            } else {
                // An invitation to a single occurrence arrives without its master: show it on its own.
                orphans.append(EventSeries(master: exception))
            }
        }
        return order.compactMap { masters[$0] } + orphans
    }
}

/// What can be read from calendar text that the parser refuses.
enum RawCalendarText {
    private static func isLineEnd(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    /// Whether a line is `word` in any case, followed only by spaces and tabs.
    private static func isMarker(_ line: ArraySlice<Unicode.Scalar>, _ word: String) -> Bool {
        let expected = Array(word.unicodeScalars)
        guard line.count >= expected.count else { return false }
        for (scalar, wanted) in zip(line, expected) where String(scalar).uppercased() != String(wanted) {
            return false
        }
        return line.dropFirst(expected.count).allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// Calls `keep` with each `BEGIN:VEVENT` to `END:VEVENT` block and removes those it refuses.
    static func replacingEventBlocks(in text: String, keep: (String) -> Bool) -> String {
        let scalars = Array(text.unicodeScalars)
        // Each line as the range of its content, without its line end.
        var lines: [Range<Int>] = []
        var start = 0
        for (index, scalar) in scalars.enumerated() where isLineEnd(scalar) {
            lines.append(start..<index)
            start = index + 1
        }
        lines.append(start..<scalars.count)

        var out = String.UnicodeScalarView()
        var copied = 0
        var index = 0
        while index < lines.count {
            guard isMarker(scalars[lines[index]], "BEGIN:VEVENT") else {
                index += 1
                continue
            }
            // Each line is looked at a fixed number of times, however many events there are: the
            // end's position is kept, and with no end below this line there is none further down.
            guard let last = lines[index...].firstIndex(where: { isMarker(scalars[$0], "END:VEVENT") })
            else { break }
            let block = lines[index].lowerBound..<lines[last].upperBound
            out.append(contentsOf: scalars[copied..<block.lowerBound])
            if keep(String(String.UnicodeScalarView(scalars[block]))) {
                out.append(contentsOf: scalars[block])
            }
            copied = block.upperBound
            index = last + 1
        }
        out.append(contentsOf: scalars[copied...])
        return String(out)
    }

    /// SUMMARY of a VEVENT that can't be parsed, read straight from its text.
    static func title(of ics: String) -> String? {
        // Unfold: a line break followed by a space or tab continues the line.
        var unfolded: [Unicode.Scalar] = []
        let scalars = Array(ics.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let afterBreak =
                scalar == "\r" && index + 1 < scalars.count && scalars[index + 1] == "\n"
                ? index + 2
                : (scalar == "\n" ? index + 1 : -1)
            if afterBreak != -1, afterBreak < scalars.count,
                scalars[afterBreak] == " " || scalars[afterBreak] == "\t"
            {
                index = afterBreak + 1
                continue
            }
            unfolded.append(scalar)
            index += 1
        }
        for line in unfolded.split(omittingEmptySubsequences: false, whereSeparator: isLineEnd) {
            let name = Array("SUMMARY".unicodeScalars)
            guard line.count > name.count,
                zip(line, name).allSatisfy({ String($0).uppercased() == String($1) })
            else { continue }
            var rest = line.dropFirst(name.count)
            if rest.first == ";" {
                guard let colon = rest.firstIndex(of: ":") else { continue }
                rest = rest[colon...]
            }
            guard rest.first == ":" else { continue }
            var value = String.UnicodeScalarView()
            var iterator = rest.dropFirst().makeIterator()
            var pending: Unicode.Scalar?
            while let scalar = pending ?? iterator.next() {
                pending = nil
                if scalar == "\\", let next = iterator.next() {
                    if next == "," || next == ";" || next == "\\" {
                        value.append(next)
                    } else {
                        value.append(scalar)
                        pending = next
                    }
                } else {
                    value.append(scalar)
                }
            }
            let title = Values.trim(String(value))
            return title.isEmpty ? nil : title
        }
        return nil
    }
}
