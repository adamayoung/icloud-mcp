/// Builds a VTIMEZONE for an IANA zone from the system's zone data, so events we write can use
/// `DTSTART;TZID=Europe/London:...` (RFC 5545 needs a VTIMEZONE for every TZID, and a weekly meeting
/// written in UTC would drift by an hour at each DST change). A port of `vtimezone.ts`.
///
/// Where the zone's transitions follow a yearly "nth (or last) weekday of a month" rule, as in
/// Europe, North America and Australia, the observances get an RRULE, the way Apple Calendar writes
/// them. Otherwise each transition in the years covered is listed with RDATE.
enum VTimeZoneBuilder {
    private static let minute = 60_000
    private static let day = 24 * 60 * minute
    private static let weekdays = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    private struct Transition {
        /// First instant (epoch ms) of the new offset.
        var epoch: Int
        /// Offsets from UTC, in minutes, before and after.
        var from: Int
        var to: Int

        var kind: String { to > from ? "DAYLIGHT" : "STANDARD" }

        /// Wall clock of the transition in the offset it leaves, as VTIMEZONE's DTSTART wants.
        var localBefore: WallClock { VTimeZoneBuilder.utc(epoch + from * minute) }
    }

    private static func utc(_ epoch: Int) -> WallClock {
        // UTC is always known.
        (try? ZoneClock.wallClock(at: epoch, in: "UTC")) ?? WallClock(year: 1970, month: 1, day: 1)
    }

    private static func yearStart(_ year: Int) -> Int {
        ZoneClock.utcMilliseconds(WallClock(year: year, month: 1, day: 1))
    }

    /// Every offset change in `[start, end)`, found by daily sampling then bisecting to the minute.
    private static func transitions(_ zone: String, from start: Int, to end: Int) throws -> [Transition] {
        var found: [Transition] = []
        var previous = try ZoneClock.offsetMinutes(at: start, in: zone)
        var t = start
        while t < end {
            defer { t += day }
            let next = min(t + day, end)
            let offset = try ZoneClock.offsetMinutes(at: next, in: zone)
            if offset == previous { continue }
            var lo = t
            var hi = next
            while hi - lo > minute {
                let mid = lo + (hi - lo) / 2 / minute * minute
                if try ZoneClock.offsetMinutes(at: mid, in: zone) == previous { lo = mid } else { hi = mid }
            }
            found.append(Transition(epoch: hi, from: previous, to: offset))
            previous = offset
        }
        return found
    }

    private static func pad(_ value: Int, _ width: Int = 2) -> String {
        let digits = String(abs(value))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func formatLocal(_ w: WallClock) -> String {
        "\(pad(w.year, 4))\(pad(w.month))\(pad(w.day))T\(pad(w.hour))\(pad(w.minute))\(pad(w.second))"
    }

    private static func formatOffset(_ minutes: Int) -> String {
        "\(minutes < 0 ? "-" : "+")\(pad(abs(minutes) / 60))\(pad(abs(minutes) % 60))"
    }

    private static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        let next =
            month == 12
            ? WallClock(year: year + 1, month: 1, day: 1) : WallClock(year: year, month: month + 1, day: 1)
        return utc(ZoneClock.utcMilliseconds(next) - day).day
    }

    private static func weekday(_ w: WallClock) -> String {
        let days = ZoneClock.utcMilliseconds(WallClock(year: w.year, month: w.month, day: w.day)) / day
        // 1 January 1970 was a Thursday.
        return weekdays[((days + 4) % 7 + 7) % 7]
    }

    private struct Shape: Equatable {
        var month: Int
        var weekday: String
        var time: Int
        var from: Int
        var to: Int
    }

    /// The yearly rule every one of `transitions` (one per year) follows, if there is one.
    private static func yearlyRule(_ transitions: [Transition]) -> (month: Int, byDay: String)? {
        let shapes = transitions.map { t -> (shape: Shape, nth: Int, last: Bool) in
            let local = t.localBefore
            return (
                Shape(
                    month: local.month, weekday: weekday(local), time: local.hour * 60 + local.minute,
                    from: t.from, to: t.to),
                (local.day + 6) / 7,
                local.day + 7 > daysInMonth(local.year, local.month)
            )
        }
        guard let first = shapes.first, shapes.allSatisfy({ $0.shape == first.shape }) else { return nil }
        if shapes.allSatisfy(\.last) { return (first.shape.month, "-1\(first.shape.weekday)") }
        if shapes.allSatisfy({ $0.nth == first.nth }) {
            return (first.shape.month, "\(first.nth)\(first.shape.weekday)")
        }
        return nil
    }

    private static func observance(_ kind: String, _ from: Int, _ to: Int, _ lines: [String]) -> [String] {
        ["BEGIN:\(kind)", "TZOFFSETFROM:\(formatOffset(from))", "TZOFFSETTO:\(formatOffset(to))"] + lines
            + ["END:\(kind)"]
    }

    /// Observances following a yearly RRULE, or nil when the zone doesn't follow one.
    private static func ruleObservances(_ zone: String, _ fromYear: Int) throws -> [String]? {
        let perYear = try (fromYear...fromYear + 3).map {
            try transitions(zone, from: yearStart($0), to: yearStart($0 + 1))
        }
        guard perYear.allSatisfy({ $0.count == 2 }) else { return nil }
        var lines: [String] = []
        for kind in ["DAYLIGHT", "STANDARD"] {
            let ofKind = perYear.map { $0.filter { $0.kind == kind } }
            guard ofKind.allSatisfy({ $0.count == 1 }) else { return nil }
            let transitions = ofKind.compactMap(\.first)
            guard let rule = yearlyRule(transitions), let first = transitions.first else { return nil }
            lines += observance(
                kind, first.from, first.to,
                [
                    "DTSTART:\(formatLocal(first.localBefore))",
                    "RRULE:FREQ=YEARLY;BYMONTH=\(rule.month);BYDAY=\(rule.byDay)",
                ])
        }
        return lines
    }

    /// One observance per kind of change, each listing its transitions with RDATE.
    private static func listedObservances(_ zone: String, _ fromYear: Int, _ toYear: Int) throws -> [String] {
        var order: [String] = []
        var groups: [String: [Transition]] = [:]
        for t in try transitions(zone, from: yearStart(fromYear), to: yearStart(toYear + 1)) {
            let key = "\(t.kind) \(t.from) \(t.to)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(t)
        }
        return order.flatMap { key -> [String] in
            guard let group = groups[key], let first = group.first else { return [] }
            // The first onset is listed as an RDATE too: ical.js ignores DTSTART once RDATEs are present.
            return observance(
                first.kind, first.from, first.to,
                ["DTSTART:\(formatLocal(first.localBefore))"]
                    + group.map { "RDATE:\(formatLocal($0.localBefore))" })
        }
    }

    /// A VTIMEZONE (as iCalendar lines, without line endings) for `zone`, good for times from
    /// `fromYear` to `toYear`. A zone with a yearly rule is good for any later year too, as long as
    /// the rule holds. `zone` must be a valid IANA zone other than UTC.
    static func lines(_ zone: String, fromYear: Int, toYear: Int) throws -> [String] {
        // Start a year early, so the first observance is in force before the first event.
        let start = fromYear - 1
        var body = try ruleObservances(zone, start)
        if body == nil {
            body = try listedObservances(zone, start, max(toYear, fromYear) + 1)
            if body?.isEmpty == true {
                let offset = try ZoneClock.offsetMinutes(at: yearStart(fromYear), in: zone)
                body = observance("STANDARD", offset, offset, ["DTSTART:19700101T000000"])
            }
        }
        return ["BEGIN:VTIMEZONE", "TZID:\(zone)"] + (body ?? []) + ["END:VTIMEZONE"]
    }
}
