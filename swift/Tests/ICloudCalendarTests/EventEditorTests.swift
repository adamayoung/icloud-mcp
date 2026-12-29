import Foundation
import ICloudCore
import Testing

@testable import ICloudCalendar

/// Holds the event editing code to the `.ics` the TypeScript `edit.ts` would save, which
/// `test/fixtures/parity/calendar.edit.jsonl` records.
@Suite struct EventEditCorpusTests {
    @Test func editsEventsAsTheTypeScriptServerDoes() throws {
        let cases = try ParityCase.load("calendar.edit")
        #expect(cases.count >= 150)
        var different: [String] = []
        var kinds: Set<String> = []
        for item in cases {
            let answer = try Self.edit(item.input)
            kinds.formUnion(answer.keys)
            if answer as NSDictionary != item.expected { different.append(item.id) }
        }
        #expect(different.isEmpty, "\(different.count) of \(cases.count) differ: \(different.prefix(10))")
        // The corpus has saved resources, refusals and missing events, so each path is compared.
        #expect(kinds.isSuperset(of: ["ics", "keptOccurrences", "refused", "missing"]))
    }

    private static func change(_ fields: [String: Any], _ name: String) -> Change<String> {
        guard let value = fields[name] else { return .keep }
        return (value as? String).map { .set($0) } ?? .clear
    }

    static func edit(_ input: [String: Any]) throws -> [String: Any] {
        let zone = try #require(input["zone"] as? String)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = try #require(input["now"] as? String)
        let now = try #require(formatter.date(from: stamp))
        let ics = input["ics"] as? String ?? ""
        let fields = input["fields"] as? [String: Any] ?? [:]
        let recurrenceID = input["recurrenceId"] as? String
        let changes = EventChanges(
            title: fields["title"] as? String, start: fields["start"] as? String,
            end: fields["end"] as? String,
            allDay: fields["allDay"] as? Bool, timeZone: fields["timeZone"] as? String,
            location: change(fields, "location"), description: change(fields, "description"),
            availability: (fields["availability"] as? String).flatMap(EventAvailability.init(rawValue:)),
            alarmMinutesBefore: fields["alarmMinutesBefore"] as? [Int],
            recurrenceRule: change(fields, "recurrenceRule"))

        let edit: EventEdits.Edit
        switch try #require(input["change"] as? String) {
        case "create":
            let title = try #require(changes.title)
            let start = try #require(changes.start)
            edit = .create(
                NewEvent(
                    title: title, start: start, end: changes.end,
                    allDay: changes.allDay, timeZone: changes.timeZone,
                    location: changes.location.applied(to: nil),
                    description: changes.description.applied(to: nil), availability: changes.availability,
                    alarmMinutesBefore: changes.alarmMinutesBefore,
                    recurrenceRule: changes.recurrenceRule.applied(to: nil)),
                uid: "NEW-1", productID: "-//icloud-mcp//0.1.0//EN")
        case "cancel": edit = .cancel(recurrenceID: recurrenceID ?? "")
        case "reply":
            let reply = try #require(InvitationReply(rawValue: input["reply"] as? String ?? "accepted"))
            edit = .reply(reply, recurrenceID: recurrenceID, me: ["me@example.com"])
        default:
            let source = EventSource(
                id: EventID(rawValue: "home/event.ics"), calendarID: "home", calendarName: "Home")
            guard
                let current = EventReader.find(
                    ics, source: source, recurrenceID: recurrenceID, format: EventFormat(rangeTimeZone: zone))
            else { return ["missing": true] }
            edit = .update(changes, recurrenceID: recurrenceID, current: current)
        }
        // The stored answers are the TypeScript server's, which names its tool here.
        var advice = CalendarAdvice.plain
        advice.findOccurrence = "Use the recurrenceId from calendar_list_events."
        switch EventEdits.apply(
            edit, to: ics, defaultZone: zone, floatingZone: zone, now: now, advice: advice)
        {
        case .failed: return ["error": true]
        case .refused(let message): return ["refused": message]
        case .resource(let ics, let kept):
            var answer: [String: Any] = ["ics": ics ?? NSNull()]
            if let kept {
                answer["keptOccurrences"] = kept.map { ["recurrenceId": $0.recurrenceID, "keeps": $0.keeps] }
            }
            return answer
        }
    }
}

/// The tests of `test/calendar/vtimezone.test.ts`.
@Suite struct VTimeZoneBuilderTests {
    /// A weekly 09:00 event in `zone` with the generated VTIMEZONE, expanded over `start`..`end`.
    private static func weeklyAtNine(_ zone: String, firstDay: String, _ start: String, _ end: String) throws
        -> [String]
    {
        let year = try #require(Int(firstDay.prefix(4)))
        let day = firstDay.filter { $0 != "-" }
        let ics =
            (["BEGIN:VCALENDAR", "VERSION:2.0"]
            + (try VTimeZoneBuilder.lines(zone, fromYear: year, toYear: year + 10))
            + [
                "BEGIN:VEVENT", "UID:tz-test", "DTSTAMP:20261101T000000Z",
                "DTSTART;TZID=\(zone):\(day)T090000",
                "DTEND;TZID=\(zone):\(day)T100000", "RRULE:FREQ=WEEKLY", "SUMMARY:Weekly", "END:VEVENT",
                "END:VCALENDAR",
            ]).joined(separator: "\r\n")
        let from = try #require(CalendarTime.instant(start, in: "UTC"))
        let to = try #require(CalendarTime.instant(end, in: "UTC"))
        return EventReader.expand(
            ics, source: EventSource(id: EventID(rawValue: "c/e.ics"), calendarID: "c", calendarName: nil),
            range: from..<to, format: EventFormat(rangeTimeZone: "UTC")
        ).events.map { CalendarTime.utcText($0.start) }
    }

    @Test func writesLondonAsYearlyLastSundayRules() throws {
        #expect(
            try VTimeZoneBuilder.lines("Europe/London", fromYear: 2026, toYear: 2026) == [
                "BEGIN:VTIMEZONE", "TZID:Europe/London", "BEGIN:DAYLIGHT", "TZOFFSETFROM:+0000",
                "TZOFFSETTO:+0100",
                "DTSTART:20250330T010000", "RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU", "END:DAYLIGHT",
                "BEGIN:STANDARD",
                "TZOFFSETFROM:+0100", "TZOFFSETTO:+0000", "DTSTART:20251026T020000",
                "RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU", "END:STANDARD", "END:VTIMEZONE",
            ])
    }

    @Test func writesNewYorkAsSecondAndFirstSundayRules() throws {
        let lines = try VTimeZoneBuilder.lines("America/New_York", fromYear: 2026, toYear: 2026)
        #expect(lines.contains("RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU"))
        #expect(lines.contains("RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU"))
    }

    @Test func writesASingleObservanceForAZoneWithoutDST() throws {
        #expect(
            try VTimeZoneBuilder.lines("Asia/Tokyo", fromYear: 2026, toYear: 2026) == [
                "BEGIN:VTIMEZONE", "TZID:Asia/Tokyo", "BEGIN:STANDARD", "TZOFFSETFROM:+0900",
                "TZOFFSETTO:+0900",
                "DTSTART:19700101T000000", "END:STANDARD", "END:VTIMEZONE",
            ])
    }

    @Test func keepsALondonWeeklyMeetingAtNineAcrossTheClockChange() throws {
        #expect(
            try Self.weeklyAtNine("Europe/London", firstDay: "2027-03-15", "2027-03-15", "2027-04-06") == [
                "2027-03-15T09:00:00.000Z", "2027-03-22T09:00:00.000Z", "2027-03-29T08:00:00.000Z",
                "2027-04-05T08:00:00.000Z",
            ])
    }

    @Test func followsSouthernHemisphereRulesYearsLater() throws {
        // AEDT (+11) until the first Sunday of April, then AEST (+10).
        #expect(
            try Self.weeklyAtNine("Australia/Sydney", firstDay: "2026-12-28", "2030-03-24", "2030-04-15") == [
                "2030-03-24T22:00:00.000Z", "2030-03-31T22:00:00.000Z", "2030-04-07T23:00:00.000Z",
                "2030-04-14T23:00:00.000Z",
            ])
    }

    @Test func listsTransitionsForAZoneWithoutAYearlyRule() throws {
        // Morocco moves its clocks around Ramadan, which follows the lunar calendar.
        let lines = try VTimeZoneBuilder.lines("Africa/Casablanca", fromYear: 2026, toYear: 2027)
        #expect(lines.contains { $0.hasPrefix("RDATE:") })
        #expect(!lines.contains { $0.hasPrefix("RRULE:") })
        #expect(
            try Self.weeklyAtNine("Africa/Casablanca", firstDay: "2026-01-05", "2026-01-05", "2026-01-06")
                == ["2026-01-05T08:00:00.000Z"])
    }

    @Test func refusesAZoneTheSystemDoesNotKnow() {
        #expect(throws: (any Error).self) {
            try VTimeZoneBuilder.lines("Mars/Olympus", fromYear: 2026, toYear: 2026)
        }
    }
}
