import ICalRecurrence
import Testing

/// The wall clock in the time's own zone, as the comparison runner prints it.
func wallClock(_ time: ICalTime) -> String {
    func pad(_ value: Int, _ width: Int = 2) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
    let date = "\(pad(time.year, 4))-\(pad(time.month))-\(pad(time.day))"
    if time.isDate { return date }
    return "\(date)T\(pad(time.hour)):\(pad(time.minute)):\(pad(time.second))\(time.zone == .utc ? "Z" : "")"
}

/// Up to `limit` occurrences of a rule and how the list ended: complete, limit or error.
func expand(start: String, rule: String, limit: Int = 8) -> (times: [String], end: String) {
    var times: [String] = []
    do {
        let iterator = try ICalRecurrenceRule(icalendar: rule).iterator(start: try ICalTime(jcal: start))
        while times.count < limit {
            guard let time = try iterator.nextOccurrence() else { return (times, "complete") }
            times.append(wallClock(time))
        }
        return (times, "limit")
    } catch {
        return (times, "error")
    }
}

/// Rules where ical.js departs from RFC 5545 or is lenient, with the answers ical.js 2.2.1 gives
/// (behind the server's loop limit). They are listed in `swift/docs/recurrence-parity.md`.
@Suite struct RuleQuirkTests {
    static let cases: [(start: String, rule: String, times: [String], end: String)] = [
        (
            "2026-01-05T09:00:00", "FREQ=YEARLY;BYWEEKNO=20;BYDAY=MO;COUNT=6",
            [
                "2026-01-05T09:00:00", "2026-01-12T09:00:00", "2026-01-19T09:00:00", "2026-01-26T09:00:00",
                "2026-02-02T09:00:00", "2026-02-09T09:00:00",
            ], "complete"
        ),
        ("2026-01-05T09:00:00", "FREQ=YEARLY;BYWEEKNO=20;COUNT=3", [], "complete"),
        (
            "2026-01-05T09:00:00", "FREQ=YEARLY;BYWEEKNO=20,21;BYDAY=MO;COUNT=6",
            [
                "2026-01-05T09:00:00", "2026-01-12T09:00:00", "2026-01-19T09:00:00", "2026-01-26T09:00:00",
                "2026-02-02T09:00:00", "2026-02-09T09:00:00",
            ], "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=WEEKLY;BYDAY=MO,WE,FR;BYSETPOS=1;COUNT=5",
            [
                "2026-01-02T09:00:00", "2026-01-05T09:00:00", "2026-01-07T09:00:00", "2026-01-09T09:00:00",
                "2026-01-12T09:00:00",
            ], "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=YEARLY;BYDAY=12MO;COUNT=3",
            ["2026-01-12T09:00:00", "2027-01-11T09:00:00", "2028-01-10T09:00:00"], "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=YEARLY;BYDAY=-12MO;COUNT=3",
            ["2026-01-12T09:00:00", "2027-01-11T09:00:00", "2028-01-10T09:00:00"], "complete"
        ),
        ("2026-01-01T09:00:00", "FREQ=DAILY;BYDAY=1MO;COUNT=3", ["2026-01-01T09:00:00"], "complete"),
        ("2026-02-01", "FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30", ["2026-02-01"], "complete"),
        (
            "2026-01-31T09:00:00", "FREQ=MONTHLY;COUNT=4",
            ["2026-01-31T09:00:00", "2026-03-31T09:00:00", "2026-05-31T09:00:00", "2026-07-31T09:00:00"],
            "complete"
        ),
        ("2024-02-29", "FREQ=YEARLY;COUNT=3", ["2024-02-29", "2025-03-01", "2026-03-01"], "complete"),
        (
            "2026-03-27T09:00:00", "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1;COUNT=4",
            ["2026-03-31T09:00:00", "2026-04-30T09:00:00", "2026-05-29T09:00:00", "2026-06-30T09:00:00"],
            "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=DAILY;COUNT=0;UNTIL=20260103T090000",
            ["2026-01-01T09:00:00", "2026-01-02T09:00:00", "2026-01-03T09:00:00"], "complete"
        ),
        ("2026-01-01T09:00:00", "FREQ=DAILY;COUNT=-1", [], "complete"),
        (
            "2026-01-01T09:00:00", "FREQ=DAILY;INTERVAL=0;COUNT=3",
            ["2026-01-01T09:00:00", "2026-01-02T09:00:00", "2026-01-03T09:00:00"], "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=DAILY;BYHOUR=3x;COUNT=2",
            ["2026-01-02T03:00:00", "2026-01-03T03:00:00"], "complete"
        ),
        ("2026-01-01T09:00:00", "FREQ=DAILY;BYHOUR=1e3;COUNT=2", [], "error"),
        ("2026-01-01T09:00:00", "FREQ=MONTHLY;BYYEARDAY=1;COUNT=2", [], "error"),
        ("2026-01-01T09:00:00", "FREQ=YEARLY;BYYEARDAY=1;BYMONTH=1;COUNT=2", [], "error"),
        ("2026-01-01T09:00:00", "COUNT=2", [], "error"),
        (
            "2026-13-40T25:00:00", "FREQ=DAILY;INTERVAL=4;COUNT=3",
            ["2027-02-13T01:00:00", "2027-02-17T01:00:00", "2027-02-21T01:00:00"], "complete"
        ),
        ("2026-01-01T09:00:00", "FREQ=MONTHLY;BYDAY=6MO;COUNT=2", [], "error"),
        (
            "2026-01-01T09:00:00Z", "FREQ=DAILY;UNTIL=20260103T090000Z",
            ["2026-01-01T09:00:00Z", "2026-01-02T09:00:00Z", "2026-01-03T09:00:00Z"], "complete"
        ),
        (
            "2026-01-01T09:00:00", "FREQ=HOURLY;BYMONTHDAY=1;BYSETPOS=2;COUNT=3",
            ["2026-01-01T09:00:00", "2026-01-01T10:00:00", "2026-01-01T11:00:00"], "complete"
        ),
    ]

    @Test(arguments: cases.indices) func matchesICALJS(_ index: Int) {
        let expected = Self.cases[index]
        let got = expand(start: expected.start, rule: expected.rule)
        #expect(got.times == expected.times, "\(expected.rule) from \(expected.start)")
        #expect(got.end == expected.end, "\(expected.rule) from \(expected.start)")
    }
}

@Suite struct ValueTests {
    @Test func timeReadsBackNormalisedAndKeepsWhatWasWritten() throws {
        let time = try ICalTime(icalendar: "20261340T250000")
        #expect(time.description == "2027-02-10T01:00:00")
        #expect(time != (try ICalTime(icalendar: "20270210T010000")))
        #expect(try ICalTime(icalendar: "20261203").isDate)
        #expect(try ICalTime(icalendar: "20261203T090000Z").zone == .utc)
        #expect(try ICalTime(icalendar: "20261203T090000Z").icalendarText == "20261203T090000Z")
    }

    @Test func timeRejectsWhatICALJSRejects() {
        #expect(throws: ICalRecurrenceError.self) { try ICalTime(icalendar: "2026") }
        #expect(throws: ICalRecurrenceError.self) { try ICalTime(icalendar: "20261203T09") }
        #expect(throws: ICalRecurrenceError.self) { try ICalTime(icalendar: "not a date at all") }
    }

    @Test func unixTimeReadsFloatingAsUTC() throws {
        #expect(try ICalTime(icalendar: "19700102T000000").unixTime() == 86400)
        #expect(try ICalTime(icalendar: "19700102").unixTime() == 86400)
    }

    @Test func durationParsesAndPrints() throws {
        #expect(try ICalDuration(icalendar: "PT1H30M").totalSeconds == 5400)
        #expect(try ICalDuration(icalendar: "-P1D").totalSeconds == -86400)
        #expect(try ICalDuration(icalendar: "P2W").description == "P2W")
        #expect(ICalDuration(seconds: 90000).description == "P1DT1H")
        #expect(ICalDuration(seconds: 0).description == "PT0S")
        #expect(throws: ICalRecurrenceError.self) { try ICalDuration(icalendar: "P") }
        #expect(throws: ICalRecurrenceError.self) { try ICalDuration(icalendar: "PTxM") }
    }

    @Test func rulePrintsAsICALJSWritesIt() throws {
        let rule = try ICalRecurrenceRule(
            icalendar: "BYDAY=MO,MO,WE;FREQ=WEEKLY;UNTIL=20261231T000000Z;WKST=SU")
        #expect(rule.description == "FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20261231T000000Z;WKST=SU")
        #expect(rule.days == ["MO", "WE"])
        #expect(rule.weekStart == 1)
    }

    @Test func ruleRejectsWhatICALJSRejects() {
        for text in [
            "FREQ=FORTNIGHTLY", "FREQ=DAILY;BYDAY=XX", "FREQ=DAILY;WKST=1", "FREQ=DAILY;BYMONTH=13", "FREQ",
        ] {
            #expect(throws: ICalRecurrenceError.self, "\(text)") { try ICalRecurrenceRule(icalendar: text) }
        }
    }

    @Test func offsetsParseToSeconds() throws {
        #expect(try ICalObservance.offsetSeconds(icalendar: "+0530") == 19800)
        #expect(try ICalObservance.offsetSeconds(icalendar: "-0500") == -18000)
        // ical.js drops the seconds of an offset.
        #expect(try ICalObservance.offsetSeconds(icalendar: "-050030") == -18000)
    }
}

@Suite struct ZoneTests {
    static func eastern() throws -> ICalTimeZone {
        ICalTimeZone(
            tzid: "Custom Eastern",
            observances: [
                ICalObservance(
                    isDaylight: true, start: try ICalTime(icalendar: "20070311T020000"), offsetFrom: -18000,
                    offsetTo: -14400,
                    rule: try ICalRecurrenceRule(icalendar: "FREQ=YEARLY;BYMONTH=3;BYDAY=2SU")),
                ICalObservance(
                    isDaylight: false, start: try ICalTime(icalendar: "20071104T020000"), offsetFrom: -14400,
                    offsetTo: -18000,
                    rule: try ICalRecurrenceRule(icalendar: "FREQ=YEARLY;BYMONTH=11;BYDAY=1SU")),
            ])
    }

    @Test func offsetFollowsTheZoneRules() throws {
        let zone = ICalZone.defined(try Self.eastern())
        #expect(try ICalTime(icalendar: "20260115T120000", zone: zone).utcOffset() == -18000)
        #expect(try ICalTime(icalendar: "20260715T120000", zone: zone).utcOffset() == -14400)
        #expect(try ICalTime(icalendar: "20260715T120000", zone: zone).unixTime() == 1_784_131_200)
    }

    @Test func tzidResolvesAsInICALJS() throws {
        let eastern = try Self.eastern()
        #expect(ICalZone.resolve(tzid: "Custom Eastern", definitions: [eastern]) == .defined(eastern))
        #expect(ICalZone.resolve(tzid: "Europe/London", definitions: [eastern]) == .floating)
        #expect(ICalZone.resolve(tzid: "UTC", definitions: []) == .utc)
        #expect(ICalZone.resolve(tzid: nil, definitions: [eastern]) == .floating)
        #expect(
            ICalZone.resolve(tzid: "Custom Eastern", definitions: [eastern], insideObservance: true)
                == .floating)
    }

    @Test func unreadableZoneThrowsWhenUsed() throws {
        let zone = ICalZone.defined(ICalTimeZone(unreadableWithTZID: "Broken"))
        let time = try ICalTime(icalendar: "20260115T120000", zone: zone)
        #expect(throws: ICalRecurrenceError.self) { try time.unixTime() }
    }
}

@Suite struct SeriesTests {
    static func utc(_ text: String) throws -> ICalTime { try ICalTime(icalendar: text) }

    static func series() throws -> ICalSeries {
        var series = ICalSeries(
            master: ICalEventTimes(
                start: .value(try utc("20260105T090000Z")), end: .value(try utc("20260105T100000Z")),
                rules: .value([try ICalRecurrenceRule(icalendar: "FREQ=DAILY;COUNT=6")]),
                excludedDates: .value([.time(try utc("20260106T090000Z"))])))
        try series.relate(
            override: ICalEventTimes(
                start: .value(try utc("20260107T130000Z")), end: .value(try utc("20260107T133000Z")),
                recurrenceID: .value(try utc("20260107T090000Z"))))
        try series.relate(
            override: ICalEventTimes(
                start: .value(try utc("20260109T110000Z")), end: .value(try utc("20260109T130000Z")),
                recurrenceID: .value(try utc("20260109T090000Z")), modifiesFuture: true))
        return series
    }

    @Test func appliesExclusionsOverridesAndThisAndFuture() throws {
        let series = try Self.series()
        let iterator = try series.iterator()
        var lines: [String] = []
        while let time = try iterator.next() {
            let occurrence = try series.details(for: time)
            let who = occurrence.override.map { "override \($0)" } ?? "master"
            lines.append("\(wallClock(occurrence.start)) to \(wallClock(occurrence.end)) \(who)")
        }
        // The answers ical.js gives for the same file.
        #expect(
            lines == [
                "2026-01-05T09:00:00Z to 2026-01-05T10:00:00Z master",
                "2026-01-07T13:00:00Z to 2026-01-07T13:30:00Z override 0",
                "2026-01-08T09:00:00Z to 2026-01-08T10:00:00Z master",
                "2026-01-09T11:00:00Z to 2026-01-09T13:00:00Z override 1",
                "2026-01-10T11:00:00Z to 2026-01-10T13:00:00Z override 1",
            ])
        #expect(iterator.isComplete)
    }

    @Test func aBadOverrideFailsOnlyItsOwnOccurrence() throws {
        var series = ICalSeries(
            master: ICalEventTimes(
                start: .value(try Self.utc("20260105T090000Z")),
                rules: .value([try ICalRecurrenceRule(icalendar: "FREQ=DAILY;COUNT=2")])))
        try series.relate(
            override: ICalEventTimes(
                start: .unreadable, recurrenceID: .value(try Self.utc("20260106T090000Z"))))
        let first = try Self.utc("20260105T090000Z")
        let second = try Self.utc("20260106T090000Z")
        #expect(try series.details(for: first).override == nil)
        #expect(series.override(at: first) == nil)
        #expect(series.override(at: second) == 0)
        #expect(throws: ICalRecurrenceError.self) { try series.details(for: second) }
    }

    @Test func anOverrideWithoutAReadableRecurrenceIDIsRefused() throws {
        var series = try Self.series()
        #expect(throws: ICalRecurrenceError.self) {
            try series.relate(override: ICalEventTimes(start: .absent, recurrenceID: .unreadable))
        }
        #expect(series.overrides.count == 2)
    }

    @Test func aPeriodOccurrenceThrows() throws {
        let series = ICalSeries(
            master: ICalEventTimes(
                start: .value(try Self.utc("20260105T090000Z")),
                rules: .value([try ICalRecurrenceRule(icalendar: "FREQ=DAILY;COUNT=2")]),
                extraDates: .value([.period(try ICalPeriod(icalendar: "20260106T120000Z/PT1H"))])))
        let iterator = try series.iterator()
        #expect(try iterator.next()?.description == "2026-01-05T09:00:00Z")
        #expect(try iterator.next()?.description == "2026-01-06T09:00:00Z")
        #expect(throws: ICalRecurrenceError.periodOccurrence) { try iterator.next() }
    }

    /// ical.js leaves out the start of an event that has extra dates and no rule.
    @Test func extraDatesWithoutARuleSkipTheStart() throws {
        let series = ICalSeries(
            master: ICalEventTimes(
                start: .value(try Self.utc("20260105T090000Z")),
                extraDates: .value([.time(try Self.utc("20260106T120000Z"))])))
        let iterator = try series.iterator()
        #expect(try iterator.next()?.description == "2026-01-06T12:00:00Z")
        #expect(try iterator.next() == nil)
    }

    @Test func aSingleEventHasOneOccurrence() throws {
        let event = ICalEventTimes(start: .value(try ICalTime(icalendar: "20260105")))
        #expect(!event.isRecurring)
        #expect(try event.endDate().description == "2026-01-06")
        let iterator = try ICalSeries(master: event).iterator()
        #expect(try iterator.next()?.description == "2026-01-05")
        #expect(try iterator.next() == nil)
    }
}
