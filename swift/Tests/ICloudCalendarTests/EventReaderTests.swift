import Foundation
import TestSupport
import Testing

@testable import ICloudCalendar

/// The tests of `test/calendar/events.test.ts`, on the same fixtures.
@Suite struct EventReaderTests {
    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: RepoPaths.fixtures.appending(path: "ical/\(name).ics"), encoding: .utf8)
    }

    static let source = EventSource(
        id: EventID(rawValue: "home/event.ics"), calendarID: "home", calendarName: "Home")
    static let utc = EventFormat(rangeTimeZone: "UTC")

    static func at(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    static func expand(
        _ ics: String, _ start: String, _ end: String, _ format: EventFormat = utc
    ) throws -> [EventSummary] {
        EventReader.expand(ics, source: source, range: try at(start)..<(try at(end)), format: format).events
            .map(\.event)
    }

    /// A subscribed feed is someone else's text, up to 20 MB of it. These took minutes when the time
    /// to read one grew with the square of its size.
    @Test(.timeLimit(.minutes(1))) func readsALargeFeedWithABadEventOrAVeryLongLine() throws {
        var feed = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n"
        for index in 0..<20_000 {
            feed += "BEGIN:VEVENT\r\nUID:u\(index)@example.com\r\nDTSTART:20261201T100000Z\r\n"
            if index == 7 { feed += "NOT A CONTENT LINE\r\n" }
            feed += "SUMMARY:Event \(index)\r\nEND:VEVENT\r\n"
        }
        feed += "END:VCALENDAR\r\n"
        let found = EventReader.expand(
            feed, source: Self.source,
            range: try Self.at("2026-12-01T00:00:00Z")..<(try Self.at("2026-12-02T00:00:00Z")),
            format: Self.utc)
        #expect(found.events.count == 19_999)
        #expect(found.unreadable == ["Event 7"])

        let parameters =
            String(repeating: ";X-A=b", count: 900) + ";CN=" + String(repeating: "a", count: 2_000_000)
        let long =
            "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:x\r\nDTSTART:20261201T100000Z\r\nSUMMARY:Long\r\n"
            + "ATTENDEE\(parameters):mailto:a@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        #expect(
            try Self.expand(long, "2026-12-01T00:00:00Z", "2026-12-02T00:00:00Z").map(\.title) == ["Long"])
    }

    @Test func returnsATimedEventInItsOwnZoneResolvedThroughTheVTIMEZONE() throws {
        let events = try Self.expand(
            try Self.fixture("single-event"), "2026-12-01T00:00:00Z", "2026-12-08T00:00:00Z")
        #expect(
            events == [
                EventSummary(
                    id: Self.source.id, calendarID: "home", calendarName: "Home", uid: "single-1",
                    recurrenceID: nil,
                    recurring: false, title: "Design review",
                    time: EventTime(
                        start: "2026-12-03T09:00:00-05:00", end: "2026-12-03T10:00:00-05:00", allDay: false,
                        timeZone: "America/New_York"),
                    location: "Room 4", status: "confirmed", myResponse: nil)
            ])
    }

    @Test func convertsToADisplayTimeZoneWhenAsked() throws {
        let events = try Self.expand(
            try Self.fixture("single-event"), "2026-12-01T00:00:00Z", "2026-12-08T00:00:00Z",
            EventFormat(displayTimeZone: "Europe/Paris", rangeTimeZone: "UTC"))
        #expect(events.first?.time.start == "2026-12-03T15:00:00+01:00")
        #expect(events.first?.time.timeZone == "America/New_York")
    }

    @Test func dropsEventsOutsideTheRangeWithAnExclusiveEnd() throws {
        let single = try Self.fixture("single-event")
        #expect(try Self.expand(single, "2026-12-03T15:00:00Z", "2026-12-04T00:00:00Z").isEmpty)
        #expect(try Self.expand(single, "2026-12-03T00:00:00Z", "2026-12-03T14:00:00Z").isEmpty)
        #expect(try Self.expand(single, "2026-12-03T14:59:00Z", "2026-12-03T15:00:00Z").count == 1)
    }

    @Test func returnsAllDayEventsAsDatesReadInTheRangeZone() throws {
        let allDay = try Self.fixture("all-day-event")
        let events = try Self.expand(allDay, "2026-12-06T00:00:00Z", "2026-12-07T00:00:00Z")
        #expect(
            events.first?.time
                == EventTime(start: "2026-12-05", end: "2026-12-07", allDay: true, timeZone: nil))
        #expect(try Self.expand(allDay, "2026-12-07T00:00:00Z", "2026-12-08T00:00:00Z").isEmpty)
        // 6 Dec 23:30 in Los Angeles is 7 Dec in UTC, so the event (ending 7 Dec 00:00) still overlaps.
        let inLA = try Self.expand(
            allDay, "2026-12-07T07:00:00Z", "2026-12-07T08:00:00Z",
            EventFormat(rangeTimeZone: "America/Los_Angeles"))
        #expect(inLA.count == 1)
    }

    @Test func expandsAWeeklySeriesWithEXDATEAndAMovedOccurrence() throws {
        let events = try Self.expand(
            try Self.fixture("weekly-event"), "2026-11-01T00:00:00Z", "2026-12-01T00:00:00Z")
        #expect(
            events.map { [$0.time.start, $0.title, $0.recurrenceID] } == [
                ["2026-11-02T09:30:00+00:00", "Standup", "2026-11-02T09:30:00Z"],
                ["2026-11-09T09:30:00+00:00", "Standup", "2026-11-09T09:30:00Z"],
                ["2026-11-23T11:00:00+00:00", "Standup (moved)", "2026-11-23T09:30:00Z"],
                ["2026-11-30T09:30:00+00:00", "Standup", "2026-11-30T09:30:00Z"],
            ])
        #expect(events.allSatisfy { $0.recurring && $0.time.timeZone == "Europe/London" })
    }

    @Test func handlesDSTInATZIDThatHasNoVTIMEZONEInTheFile() throws {
        let summer = try Self.fixture("weekly-event")
            .replacingOccurrences(of: "20261102T", with: "20260601T")
            .replacingOccurrences(of: "20261116T", with: "20260615T")
            .replacingOccurrences(of: "20261123T", with: "20260622T")
        let first = try Self.expand(summer, "2026-06-01T00:00:00Z", "2026-06-02T00:00:00Z").first
        #expect(first?.time.start == "2026-06-01T09:30:00+01:00")
        #expect(first?.recurrenceID == "2026-06-01T08:30:00Z")
    }

    @Test func walksLongRunningSeriesToTheRequestedRange() throws {
        let events = try Self.expand(
            try Self.fixture("old-daily-event"), "2026-12-03T00:00:00Z", "2026-12-05T00:00:00Z")
        #expect(events.map(\.time.start) == ["2026-12-03", "2026-12-04"])
        #expect(events.first?.recurrenceID == "2026-12-03")
    }

    @Test func leavesFloatingTimesWithoutAnOffsetUnlessADisplayZoneIsSet() throws {
        let floating = try Self.fixture("floating-event")
        let plain = try Self.expand(floating, "2026-12-03T00:00:00Z", "2026-12-04T00:00:00Z").first
        #expect(plain?.time.start == "2026-12-03T08:00:00")
        #expect(plain?.time.timeZone == nil)
        // 08:00 in Tokyo is 23:00 UTC the day before.
        let shown = try Self.expand(
            floating, "2026-12-02T23:00:00Z", "2026-12-02T23:01:00Z",
            EventFormat(displayTimeZone: "Asia/Tokyo", rangeTimeZone: "Asia/Tokyo")
        ).first
        #expect(shown?.time.start == "2026-12-03T08:00:00+09:00")
    }

    @Test func appliesDURATIONAndLabelsUTCEvents() throws {
        let event = try Self.expand(
            try Self.fixture("utc-event"), "2026-12-03T00:00:00Z", "2026-12-04T00:00:00Z"
        ).first
        #expect(
            event?.time
                == EventTime(
                    start: "2026-12-03T14:00:00+00:00", end: "2026-12-03T14:45:00+00:00", allDay: false,
                    timeZone: "UTC"
                ))
    }

    @Test func givesTimesInAZoneWithNoIANANameTheirOffsetAcrossDST() throws {
        let outlook = try Self.fixture("single-event")
            .replacingOccurrences(of: "America/New_York", with: "Eastern Standard Time")
            .replacingOccurrences(of: "SUMMARY:", with: "RRULE:FREQ=MONTHLY;INTERVAL=6;COUNT=2\r\nSUMMARY:")
        let events = try Self.expand(outlook, "2026-12-01T00:00:00Z", "2027-07-01T00:00:00Z")
        #expect(
            events.map { [$0.time.start, $0.time.end, $0.time.timeZone] } == [
                ["2026-12-03T09:00:00-05:00", "2026-12-03T10:00:00-05:00", nil],
                ["2027-06-03T09:00:00-04:00", "2027-06-03T10:00:00-04:00", nil],
            ])
        let found = EventReader.find(outlook, source: Self.source, recurrenceID: nil, format: Self.utc)
        #expect(found?.summary.time.start == "2026-12-03T09:00:00-05:00")
    }

    @Test(arguments: [
        ("RECURRENCE-ID;TZID=Europe/London:20261123T093000", "RECURRENCE-ID:never"),
        ("DTSTART;TZID=Europe/London:20261123T110000", "DTSTART:never"),
    ])
    func keepsASeriesWhoseChangedOccurrenceHasABadLine(line: String, bad: String) throws {
        let ics = try Self.fixture("weekly-event").replacingOccurrences(of: line, with: bad)
        #expect(ics.contains(bad))
        let result = EventReader.expand(
            ics, source: Self.source,
            range: try Self.at("2026-11-01T00:00:00Z")..<(try Self.at("2026-12-01T00:00:00Z")),
            format: Self.utc)
        let starts = Set(result.events.map { String($0.event.time.start.prefix(10)) })
        #expect(starts.isSuperset(of: ["2026-11-02", "2026-11-09", "2026-11-30"]))
        #expect(result.unreadable == ["Standup (moved)"])
    }

    @Test func showsAnOverrideWithNoMasterAsASingleOccurrence() throws {
        let event = try Self.expand(
            try Self.fixture("orphan-occurrence"), "2026-12-04T00:00:00Z", "2026-12-05T00:00:00Z"
        ).first
        #expect(event?.title == "Quarterly sync")
        #expect(event?.recurring == true)
        #expect(event?.recurrenceID == "2026-12-04T15:00:00Z")
        #expect(event?.time.start == "2026-12-04T16:00:00+00:00")
    }

    @Test func reportsDataThatIsNotICalendarAndReadsNothingFromIt() throws {
        let result = EventReader.expand(
            "garbage", source: Self.source,
            range: try Self.at("2026-01-01T00:00:00Z")..<(try Self.at("2027-01-01T00:00:00Z")),
            format: Self.utc)
        #expect(result == ExpandedEvents(events: [], unreadable: [nil]))
    }

    @Test func leavesOutOneEventTheParserRefusesAndNamesIt() throws {
        let good = try Self.fixture("utc-event")
        let bad = [
            "BEGIN:VEVENT", "UID:bad-1", "DTSTART:20261203T100000Z", "SUMMARY;LANGUAGE=en:Broken\\, rule ",
            "RRULE:FREQ=SOMETIMES", "END:VEVENT", "",
        ].joined(separator: "\r\n")
        let ics = good.replacingOccurrences(of: "END:VCALENDAR", with: bad + "END:VCALENDAR")
        let result = EventReader.expand(
            ics, source: Self.source,
            range: try Self.at("2026-12-03T00:00:00Z")..<(try Self.at("2026-12-04T00:00:00Z")),
            format: Self.utc)
        #expect(result.events.count == 1)
        #expect(result.unreadable == ["Broken, rule"])
    }

    @Test func filtersByTextIgnoringCaseAndAccents() throws {
        let single = try Self.fixture("single-event")
        func count(_ text: String) throws -> Int {
            EventReader.expand(
                single, source: Self.source,
                range: try Self.at("2026-12-01T00:00:00Z")..<(try Self.at("2026-12-08T00:00:00Z")),
                format: Self.utc,
                text: text
            ).events.count
        }
        #expect(try count("désign") == 1)
        #expect(try count("ALEX@example.com") == 1)
        #expect(try count("jo bloggs") == 1)
        #expect(try count("coffee") == 1)
        #expect(try count("mailto") == 0)
        #expect(try count("budget") == 0)
    }

    // MARK: find

    @Test func returnsFullDetailForASingleEvent() throws {
        let detail = try #require(
            EventReader.find(
                try Self.fixture("single-event"), source: Self.source, recurrenceID: nil, format: Self.utc))
        #expect(detail.summary.title == "Design review")
        #expect(detail.description == "Bring the mocks.\nAnd coffee.")
        #expect(detail.url == "https://example.com/meet")
        #expect(detail.organizer == EventPerson(name: "Jo Bloggs", email: "jo@example.com"))
        #expect(
            detail.attendees == [
                EventAttendee(
                    person: EventPerson(name: "Alex", email: "alex@example.com"), role: "req-participant",
                    status: "accepted"),
                EventAttendee(
                    person: EventPerson(name: nil, email: "sam@example.com"), role: "opt-participant",
                    status: "needs-action"),
            ])
        #expect(detail.recurrenceRule == nil)
        #expect(detail.availability == .busy)
        #expect(detail.categories == ["Work", "Design"])
        #expect(detail.alarms == [EventAlarm(action: "display", minutesBefore: 15, relativeTo: .start)])
        #expect(detail.attachments.isEmpty)
        #expect(detail.created == (try Self.at("2026-11-01T12:00:00Z")))
        #expect(detail.lastModified == (try Self.at("2026-11-02T08:00:00Z")))
    }

    @Test func returnsTheSeriesWithItsRuleOrOneOccurrence() throws {
        let weekly = try Self.fixture("weekly-event")
        func find(_ id: String?) -> EventDetail? {
            EventReader.find(weekly, source: Self.source, recurrenceID: id, format: Self.utc)
        }
        let series = try #require(find(nil))
        #expect(series.summary.title == "Standup")
        #expect(series.summary.time.start == "2026-11-02T09:30:00+00:00")
        #expect(series.summary.recurrenceID == nil)
        #expect(series.summary.recurring)
        #expect(series.recurrenceRule == "FREQ=WEEKLY;COUNT=10;BYDAY=MO")

        let plain = try #require(find("2026-11-30T09:30:00Z"))
        #expect(plain.summary.title == "Standup")
        #expect(plain.summary.time.start == "2026-11-30T09:30:00+00:00")
        #expect(plain.recurrenceRule == nil)
        let moved = try #require(find("2026-11-23T09:30:00Z"))
        #expect(moved.summary.title == "Standup (moved)")
        #expect(moved.summary.time.start == "2026-11-23T11:00:00+00:00")

        // An excluded date, and a time that was never an occurrence.
        #expect(find("2026-11-16T09:30:00Z") == nil)
        #expect(find("2026-11-24T09:30:00Z") == nil)
    }

    @Test func marksTransparentEventsFreeAndEventsWithoutStatusConfirmed() throws {
        let detail = try #require(
            EventReader.find(
                try Self.fixture("all-day-event"), source: Self.source, recurrenceID: nil, format: Self.utc))
        #expect(detail.availability == .free)
        #expect(detail.summary.status == "confirmed")
    }

    @Test func returnsEachAlarmTriggerSkippingApplesPlaceholder() throws {
        let ics = [
            "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:alarms-1", "DTSTART:20261211T090000Z",
            "DTEND:20261211T100000Z", "STATUS:TENTATIVE",
            "BEGIN:VALARM", "ACTION:AUDIO", "TRIGGER:-P1D", "END:VALARM",
            "BEGIN:VALARM", "ACTION:DISPLAY", "TRIGGER;RELATED=END:PT5M", "END:VALARM",
            "BEGIN:VALARM", "ACTION:EMAIL", "TRIGGER;VALUE=DATE-TIME:20261210T180000Z", "END:VALARM",
            "BEGIN:VALARM", "ACTION:NONE", "TRIGGER;VALUE=DATE-TIME:19760401T005545Z", "END:VALARM",
            "BEGIN:VALARM", "ACTION:DISPLAY", "TRIGGER:-PT90S", "END:VALARM",
            "END:VEVENT", "END:VCALENDAR", "",
        ].joined(separator: "\r\n")
        let detail = try #require(
            EventReader.find(ics, source: Self.source, recurrenceID: nil, format: Self.utc))
        #expect(detail.summary.status == "tentative")
        #expect(
            detail.alarms == [
                EventAlarm(action: "audio", minutesBefore: 1440, relativeTo: .start),
                EventAlarm(action: "display", minutesBefore: -5, relativeTo: .end),
                EventAlarm(action: "email", at: try Self.at("2026-12-10T18:00:00Z")),
                EventAlarm(action: "display", minutesBefore: 1.5, relativeTo: .start),
            ])
    }

    @Test func listsAttachmentsByWhereTheirContentIs() throws {
        let ics = [
            "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:attach-1", "DTSTART:20261211T090000Z",
            "ATTACH;FMTTYPE=Text/Plain;ENCODING=BASE64;VALUE=BINARY;X-APPLE-FILENAME=note.txt:aGVsbG8=",
            "ATTACH;MANAGED-ID=abc;FILENAME=plan.pdf;SIZE=2048;FMTTYPE=application/pdf:https://p42-caldav.icloud.com/1/a/plan.pdf",
            "ATTACH;MANAGED-ID=abc:https://evil.example.com/x/steal.pdf",
            "ATTACH:https://example.com/files/agenda.docx?v=2",
            "END:VEVENT", "END:VCALENDAR", "",
        ].joined(separator: "\r\n")
        let detail = try #require(
            EventReader.find(ics, source: Self.source, recurrenceID: nil, format: Self.utc))
        #expect(
            detail.attachments == [
                EventAttachment(
                    index: 1, filename: "note.txt", mimeType: "text/plain", size: 5, source: .inline),
                EventAttachment(
                    index: 2, filename: "plan.pdf", mimeType: "application/pdf", size: 2048, source: .icloud),
                EventAttachment(
                    index: 3, filename: "steal.pdf", source: .link,
                    url: "https://evil.example.com/x/steal.pdf"),
                EventAttachment(
                    index: 4, filename: "v=2", source: .link, url: "https://example.com/files/agenda.docx?v=2"
                ),
            ])
        let data = try #require(EventReader.attachments(ics, recurrenceID: nil, format: Self.utc))
        #expect(data[0].base64 == "aGVsbG8=")
        #expect(data[1].managedURL == "https://p42-caldav.icloud.com/1/a/plan.pdf")
        #expect(data[2].managedURL == nil)
    }

    // MARK: Invitations and feeds

    private static func invite(_ attendees: [String], _ extra: [String] = []) -> String {
        ([
            "BEGIN:VEVENT", "UID:\(attendees.joined(separator: "+"))-\(extra.count)",
            "DTSTAMP:20261101T000000Z",
            "DTSTART:20261203T140000Z", "DTEND:20261203T150000Z", "SUMMARY:Meeting",
        ]
            + extra
            + attendees.map { attendee in
                let parts = attendee.split(separator: ":")
                return "ATTENDEE;PARTSTAT=\(parts[0]):mailto:\(parts[1])"
            } + ["END:VEVENT"]).joined(separator: "\r\n")
    }

    private static func feed(_ header: [String], _ events: String...) -> String {
        (["BEGIN:VCALENDAR", "VERSION:2.0"] + header + events + ["END:VCALENDAR"]).joined(separator: "\r\n")
    }

    @Test func myResponseIsTheOwnersReply() {
        func attendance(
            organizer: String? = "boss@example.com",
            attendees: [(String, String)] = [
                ("me@example.com", "tentative"), ("other@example.com", "accepted"),
            ],
            feedOwner: String? = nil
        ) -> EventAttendance {
            EventAttendance(
                organizer: organizer, attendees: attendees.map { .init(email: $0.0, status: $0.1) },
                feedOwner: feedOwner)
        }
        let me: Set = ["me@example.com"]
        #expect(EventReader.myResponse(attendance(), me: me) == "tentative")
        #expect(EventReader.myResponse(attendance(attendees: []), me: me) == nil)
        #expect(EventReader.myResponse(attendance(), me: ["stranger@example.com"]) == nil)
        #expect(EventReader.myResponse(attendance(organizer: "me@example.com", attendees: []), me: me) == nil)
        #expect(
            EventReader.myResponse(
                attendance(organizer: "me@example.com", attendees: [("x@example.com", "accepted")]), me: me)
                == "organizer")
        #expect(EventReader.myResponse(attendance(feedOwner: "other@example.com"), me: []) == "accepted")
    }

    @Test func picksTheOneAddressInvitedToEveryEventOfAFeed() throws {
        let ics = Self.feed(
            [], Self.invite(["TENTATIVE:work@example.com"]),
            Self.invite(["ACCEPTED:work@example.com", "ACCEPTED:pal@example.com"]))
        #expect(EventReader.feedOwner(of: ics) == "work@example.com")
        let feed = EventSource(id: EventID(rawValue: ""), calendarID: "sub", calendarName: "Work")
        let result = try #require(
            EventReader.expandFeed(
                ics, source: feed,
                range: try Self.at("2026-12-01T00:00:00Z")..<(try Self.at("2026-12-05T00:00:00Z")),
                format: Self.utc))
        #expect(
            result.events.map { EventReader.myResponse($0.attendance, me: []) } == ["tentative", "accepted"])

        // Each feed event gets an id from its UID, and that id finds it again.
        let id = try #require(result.events.first?.event.id)
        #expect(id.rawValue == "sub/" + EventReader.feedResourceName(uid: "TENTATIVE:work@example.com-0"))
        #expect(id.rawValue.count == "sub/".count + 32 + ".ics".count)
        let found = EventReader.findInFeed(
            ics, source: EventSource(id: id, calendarID: "sub", calendarName: "Work"), recurrenceID: nil,
            format: Self.utc)
        #expect(found?.summary.uid == "TENTATIVE:work@example.com-0")
        #expect(found?.summary.id == id)
        #expect(
            EventReader.expandFeed(
                "garbage", source: feed, range: Date()..<Date().addingTimeInterval(1), format: Self.utc)
                == nil)
    }

    @Test func usesTheCalendarNameToBreakATieAndOtherwiseInfersNobody() {
        let tied = Self.invite(["ACCEPTED:a@example.com", "DECLINED:b@example.com"])
        #expect(EventReader.feedOwner(of: Self.feed(["X-WR-CALNAME:b@example.com"], tied)) == "b@example.com")
        #expect(EventReader.feedOwner(of: Self.feed(["X-WR-CALNAME:Work"], tied)) == nil)
        #expect(
            EventReader.feedOwner(
                of: Self.feed(
                    [], Self.invite(["ACCEPTED:a@example.com"]), Self.invite(["ACCEPTED:b@example.com"])))
                == nil)
        #expect(EventReader.feedOwner(of: Self.feed([], Self.invite([]))) == nil)
    }

    @Test func infersNobodyWhenTheAddressCouldBeAGuestTheOwnerAlwaysInvites() {
        let guest = ["DECLINED:guest@example.com"]
        func from(_ who: String) -> [String] { ["ORGANIZER:mailto:\(who)@example.com"] }
        func second(_ event: String) -> String { event.replacingOccurrences(of: "UID:", with: "UID:2-") }
        // One invitation says nothing, and neither does its changed occurrence (same UID).
        #expect(EventReader.feedOwner(of: Self.feed([], Self.invite(guest))) == nil)
        #expect(EventReader.feedOwner(of: Self.feed([], Self.invite(guest), Self.invite(guest))) == nil)
        // Always the same sender: the owner could be either of them.
        let host = Self.invite(guest, from("host"))
        #expect(EventReader.feedOwner(of: Self.feed([], host, second(host))) == nil)
        #expect(
            EventReader.feedOwner(of: Self.feed(["X-WR-CALNAME:guest@example.com"], host, second(host)))
                == "guest@example.com")
        // Different senders, or an owner who is their own guest.
        let boss = second(Self.invite(guest, from("boss")))
        #expect(EventReader.feedOwner(of: Self.feed([], host, boss)) == "guest@example.com")
        #expect(EventReader.feedOwner(of: Self.feed(["X-WR-CALNAME:host@example.com"], host, boss)) == nil)
        let own = Self.invite(guest, from("guest"))
        #expect(EventReader.feedOwner(of: Self.feed([], own, second(own))) == "guest@example.com")
    }

    @Test func treatsAnAttendeeWithoutPARTSTATAsNotAnswered() throws {
        let ics = Self.feed([], Self.invite([], ["ATTENDEE:mailto:Me@Example.com"]))
        let result = try #require(
            EventReader.expandFeed(
                ics, source: EventSource(id: EventID(rawValue: ""), calendarID: "sub"),
                range: try Self.at("2026-12-01T00:00:00Z")..<(try Self.at("2026-12-05T00:00:00Z")),
                format: Self.utc))
        let event = try #require(result.events.first)
        #expect(EventReader.myResponse(event.attendance, me: ["me@example.com"]) == "needs-action")
    }
}
