import Foundation
import ICalRecurrence

/// Test-only: runs the recurrence engine so its answers can be compared with ical.js.
///
/// Reads one JSON request per line on stdin and writes one JSON reply per line on stdout. The
/// protocol is in `docs/parity.md`.
@main
enum RecurParity {
    static func main() {
        while let line = readLine(strippingNewline: true) {
            if line.isEmpty { continue }
            let reply = answer(line)
            guard let data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) else {
                continue
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }

    static func answer(_ line: String) -> [String: Any] {
        guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else {
            return ["id": NSNull(), "unsupported": true]
        }
        let id: Any = request["id"] ?? NSNull()
        let input = request["input"] as? [String: Any] ?? [:]
        let limit = (input["limit"] as? NSNumber)?.intValue ?? 60
        switch request["op"] as? String {
        case "recur.rule":
            guard let start = input["start"] as? String, let rule = input["rule"] as? String else {
                return ["id": id, "unsupported": true]
            }
            let (times, end) = recurRule(start: start, rule: rule, limit: limit)
            return ["id": id, "output": ["times": times, "end": end]]
        case "recur.series":
            guard let ics = input["ics"] as? String else {
                return ["id": id, "unsupported": true]
            }
            let (occurrences, end) = recurSeries(ics: ics, limit: limit)
            return ["id": id, "output": ["occurrences": occurrences, "end": end]]
        default:
            return ["id": id, "unsupported": true]
        }
    }

    /// The wall clock in the time's own zone, with `Z` for UTC and just the date for a date.
    static func wallClock(_ time: ICalTime) -> String {
        func pad(_ value: Int, _ width: Int = 2) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        let date = "\(pad(time.year, 4))-\(pad(time.month))-\(pad(time.day))"
        if time.isDate { return date }
        let tzid = time.zone.tzid
        let utc = tzid == "UTC" || tzid == "Z" ? "Z" : ""
        return "\(date)T\(pad(time.hour)):\(pad(time.minute)):\(pad(time.second))\(utc)"
    }

    /// Take up to `max` items, noting whether the source finished, was cut short or threw.
    static func collect<T>(_ max: Int, _ start: () throws -> () throws -> T?) -> ([T], String) {
        var items: [T] = []
        do {
            let next = try start()
            while items.count < max {
                guard let item = try next() else { return (items, "complete") }
                items.append(item)
            }
            return (items, "limit")
        } catch {
            return (items, "error")
        }
    }

    static func recurRule(start: String, rule: String, limit: Int) -> ([String], String) {
        collect(limit) {
            let parsed = try ICalRecurrenceRule(icalendar: rule)
            let iterator = try parsed.iterator(start: try ICalTime(jcal: start))
            return { try iterator.nextOccurrence().map(wallClock) }
        }
    }

    static func recurSeries(ics: String, limit: Int) -> ([[String: Any]], String) {
        collect(limit) {
            let calendar = try MiniCalendar.parse(ics)
            let reader = SeriesReader(calendar: calendar)
            let vevents = calendar.components.filter { $0.name == "vevent" }
            guard let master = vevents.first(where: { $0.first("recurrence-id") == nil }) else {
                throw ParseError("The case has no master event")
            }
            var series = ICalSeries(master: reader.times(of: master))
            var titles: [Any] = []
            for vevent in vevents where vevent.first("recurrence-id") != nil {
                try series.relate(override: reader.times(of: vevent))
                titles.append(reader.title(of: vevent))
            }
            let masterTitle = reader.title(of: master)
            let iterator = try series.iterator()
            let expanded = series
            return {
                guard let time = try iterator.next() else { return nil }
                let occurrence = try expanded.details(for: time)
                return [
                    "recurrenceId": wallClock(occurrence.recurrenceID),
                    "start": wallClock(occurrence.start),
                    "end": wallClock(occurrence.end),
                    "title": occurrence.override.map { titles[$0] } ?? masterTitle,
                ]
            }
        }
    }
}

/// Turns the properties of a VEVENT into the typed values the engine takes, decoding each one
/// only as far as ical.js would have by the time it throws.
struct SeriesReader {
    let zones: [ICalTimeZone]

    init(calendar: MiniComponent) {
        // ical.js only looks VTIMEZONEs up when the root is a VCALENDAR.
        guard calendar.name == "vcalendar" else {
            zones = []
            return
        }
        zones = calendar.components.filter { $0.name == "vtimezone" }.compactMap { component in
            guard let tzid = component.first("tzid")?.values.first else { return nil }
            return SeriesReader.zone(MiniCalendar.unescapeText(tzid), component)
        }
    }

    private static func zone(_ tzid: String, _ component: MiniComponent) -> ICalTimeZone {
        do {
            var observances: [ICalObservance] = []
            for part in component.components {
                guard let dtstart = part.first("dtstart"), let to = part.first("tzoffsetto"),
                    let from = part.first("tzoffsetfrom")
                else { continue }
                let start = try time(dtstart, dtstart.values[0], zone: .floating)
                var rule: ICalRecurrenceRule?
                if let rrule = part.first("rrule") {
                    guard rrule.type == "recur" else { throw ParseError("RRULE is not a rule") }
                    rule = try ICalRecurrenceRule(icalendar: rrule.values[0])
                }
                let extraDates = try part.all("rdate").map { rdate in
                    try time(rdate, rdate.values[0], zone: .floating)
                }
                observances.append(
                    ICalObservance(
                        isDaylight: part.name == "daylight",
                        start: start,
                        offsetFrom: try ICalObservance.offsetSeconds(icalendar: from.values[0]),
                        offsetTo: try ICalObservance.offsetSeconds(icalendar: to.values[0]),
                        rule: rule,
                        extraDates: extraDates))
            }
            return ICalTimeZone(tzid: tzid, observances: observances)
        } catch {
            return ICalTimeZone(unreadableWithTZID: tzid)
        }
    }

    private static func time(_ property: MiniProperty, _ text: String, zone: ICalZone) throws -> ICalTime {
        switch property.type {
        case "date": try ICalTime(icalendar: text, type: .date, zone: zone)
        case "date-time": try ICalTime(icalendar: text, type: .dateTime, zone: zone)
        default: throw ParseError("not a date or date-time")
        }
    }

    private func zone(of property: MiniProperty) -> ICalZone {
        ICalZone.resolve(tzid: property.parameters["tzid"], definitions: zones)
    }

    private func timeField(_ component: MiniComponent, _ name: String) -> ICalField<ICalTime> {
        guard let property = component.first(name) else { return .absent }
        return ICalField { try SeriesReader.time(property, property.values[0], zone: zone(of: property)) }
    }

    private func dates(_ component: MiniComponent, _ name: String) -> ICalField<[ICalExtraDate]> {
        let properties = component.all(name)
        if properties.isEmpty { return .absent }
        return ICalField {
            try properties.flatMap { property in
                try property.values.map { value -> ICalExtraDate in
                    if property.type == "period" {
                        return .period(try ICalPeriod(icalendar: value, zone: zone(of: property)))
                    }
                    return .time(try SeriesReader.time(property, value, zone: zone(of: property)))
                }
            }
        }
    }

    func times(of component: MiniComponent) -> ICalEventTimes {
        let durationField: ICalField<ICalDuration>
        if let duration = component.first("duration") {
            durationField = ICalField {
                guard duration.type == "duration" else { throw ParseError("not a duration") }
                return try ICalDuration(icalendar: duration.values[0])
            }
        } else {
            durationField = .absent
        }
        let rules = component.all("rrule")
        let rulesField: ICalField<[ICalRecurrenceRule]> =
            rules.isEmpty
            ? .absent
            : ICalField {
                try rules.map { rule in
                    guard rule.type == "recur" else { throw ParseError("RRULE is not a rule") }
                    return try ICalRecurrenceRule(icalendar: rule.values[0])
                }
            }
        return ICalEventTimes(
            start: timeField(component, "dtstart"),
            end: timeField(component, "dtend"),
            duration: durationField,
            recurrenceID: timeField(component, "recurrence-id"),
            modifiesFuture: component.first("recurrence-id")?.parameters["range"] == "THISANDFUTURE",
            rules: rulesField,
            extraDates: dates(component, "rdate"),
            excludedDates: dates(component, "exdate"))
    }

    func title(of component: MiniComponent) -> Any {
        guard let summary = component.first("summary") else { return NSNull() }
        return summary.type == "text" ? MiniCalendar.unescapeText(summary.values[0]) : summary.values[0]
    }
}
