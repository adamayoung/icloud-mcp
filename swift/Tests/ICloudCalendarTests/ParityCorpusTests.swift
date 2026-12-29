import ContentLineKit
import Foundation
import ICalRecurrence
import TestSupport
import Testing

@testable import ICloudCalendar

/// Holds the calendar reader to the answers the TypeScript server gives, which
/// `test/fixtures/parity/*.jsonl` records.
@Suite struct ParityCorpusTests {
    /// The recurrence engine was first compared with ical.js through a stand-in parser. This is the
    /// same comparison through the real one: ContentLineKit, then `CalendarDocument`.
    @Test func seriesReadThroughTheParserMatchICALJS() throws {
        let cases = try ParityCase.load("recur.series")
        #expect(cases.count >= 150)
        var different: [String] = []
        for item in cases {
            let ics = try #require(item.input["ics"] as? String)
            let limit = (item.input["limit"] as? NSNumber)?.intValue ?? 60
            let answer = Self.series(ics, limit: limit) as NSDictionary
            if answer != item.expected { different.append(item.id) }
        }
        #expect(different.isEmpty, "\(different.count) of \(cases.count) differ: \(different.prefix(10))")
    }

    @Test func expandsEventsAsTheTypeScriptServerDoes() throws {
        let cases = try ParityCase.load("calendar.expand")
        #expect(cases.count >= 100)
        var different: [String] = []
        for item in cases {
            let answer = try Self.expand(item.input) as NSDictionary
            if answer != item.expected { different.append(item.id) }
        }
        #expect(different.isEmpty, "\(different.count) of \(cases.count) differ: \(different.prefix(10))")
    }

    // MARK: recur.series

    private static func wallClock(_ time: ICalTime) -> String {
        let date = ZoneClock.formatDate(year: time.year, month: time.month, day: time.day)
        if time.isDate { return date }
        let clock = WallClock(
            year: time.year, month: time.month, day: time.day, hour: time.hour, minute: time.minute,
            second: time.second)
        let tzid = time.zone.tzid
        return ZoneClock.formatFloating(clock) + (tzid == "UTC" || tzid == "Z" ? "Z" : "")
    }

    static func series(_ ics: String, limit: Int) -> [String: Any] {
        var occurrences: [[String: Any]] = []
        func answer(_ end: String) -> [String: Any] { ["occurrences": occurrences, "end": end] }
        do {
            let roots = try ICalComponent.parse(ics)
            guard roots.count == 1 else { return answer("error") }
            let document = CalendarDocument(root: roots[0])
            let events = document.events.map(document.event)
            guard let master = events.first(where: { !$0.isRecurrenceException }) else {
                return answer("error")
            }
            var series = EventSeries(master: master)
            for event in events where event.isRecurrenceException { try series.relate(event) }
            // The case asks ical.js for the iterator directly, so a missing DTSTART is not refused.
            let iterator = try series.series.iterator()
            while occurrences.count < limit {
                guard let time = try iterator.next() else { return answer("complete") }
                let occurrence = try series.occurrence(at: time)
                let title: Any =
                    occurrence.event.component.firstProperty("summary")?.values.first?.text ?? NSNull()
                occurrences.append([
                    "recurrenceId": occurrence.recurrenceID.map(wallClock) ?? NSNull(),
                    "start": wallClock(occurrence.start),
                    "end": wallClock(occurrence.end),
                    "title": title,
                ])
            }
            return answer("limit")
        } catch {
            return answer("error")
        }
    }

    // MARK: calendar.expand

    private static func instant(_ text: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try #require(formatter.date(from: text))
    }

    private static func orNull(_ value: Any?) -> Any { value ?? NSNull() }

    static func expand(_ input: [String: Any]) throws -> [String: Any] {
        let ics = try #require(input["ics"] as? String)
        let start = try instant(try #require(input["start"] as? String))
        let end = try instant(try #require(input["end"] as? String))
        let result = EventReader.expand(
            ics,
            source: EventSource(
                id: EventID(rawValue: "home/event.ics"), calendarID: "home", calendarName: "Home"),
            range: start..<end,
            format: EventFormat(
                displayTimeZone: input["displayTimeZone"] as? String,
                rangeTimeZone: try #require(input["rangeTimeZone"] as? String))
        )
        return [
            "events": result.events.map { item -> [String: Any] in
                let event = item.event
                return [
                    "event": [
                        "id": event.id.rawValue,
                        "calendarId": event.calendarID,
                        "calendarName": orNull(event.calendarName),
                        "uid": orNull(event.uid),
                        "recurrenceId": orNull(event.recurrenceID),
                        "recurring": event.recurring,
                        "title": orNull(event.title),
                        "start": event.time.start,
                        "end": event.time.end,
                        "allDay": event.time.allDay,
                        "timeZone": orNull(event.time.timeZone),
                        "location": orNull(event.location),
                        "status": orNull(event.status),
                        "myResponse": orNull(event.myResponse),
                    ] as [String: Any],
                    "startEpoch": EventReader.milliseconds(item.start),
                    "endEpoch": EventReader.milliseconds(item.end),
                    "busy": item.busy,
                    "attendance": [
                        "organizer": orNull(item.attendance.organizer),
                        "attendees": item.attendance.attendees.map {
                            ["email": $0.email, "status": $0.status]
                        },
                        "feedOwner": orNull(item.attendance.feedOwner),
                    ] as [String: Any],
                ]
            },
            "unreadable": result.unreadable.map(orNull),
        ]
    }
}

struct ParityCase {
    var id: String
    var input: [String: Any]
    var expected: NSObject

    static func load(_ operation: String) throws -> [ParityCase] {
        let file = RepoPaths.fixtures.appending(path: "parity/\(operation).jsonl")
        let cases = try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).map { line in
            let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            return ParityCase(
                id: try #require(object["id"] as? String),
                input: try #require(object["input"] as? [String: Any]),
                expected: try #require(object["expected"] as? NSObject)
            )
        }
        try #require(!cases.isEmpty)
        return cases
    }
}
