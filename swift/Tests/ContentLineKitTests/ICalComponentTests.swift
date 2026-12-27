import Testing

@testable import ContentLineKit

private func text(_ lines: String...) -> String { lines.joined(separator: "\r\n") + "\r\n" }

private func calendar(_ text: String) throws -> ICalComponent {
    let all = try ICalComponent.parse(text)
    try #require(all.count == 1)
    return all[0]
}

private let invitation = text(
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    "X-WR-CALNAME:Work",
    "BEGIN:VEVENT",
    "UID:one",
    "DTSTART;TZID=Europe/London:20261203T090000",
    "RRULE:FREQ=WEEKLY;BYDAY=MO;COUNT=10",
    "SUMMARY:Plan\\, then do",
    "X-APPLE-STRUCTURED-LOCATION;X-TITLE=\"A, B\";VALUE=URI:geo:51.5,-0.1",
    "X-UNKNOWN;X-P=1:kept\\;as\\,written",
    "ATTENDEE;CN=Alex;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:alex@example.com",
    "BEGIN:VALARM",
    "TRIGGER:-PT15M",
    "END:VALARM",
    "END:VEVENT",
    "END:VCALENDAR")

/// The edits the calendar tools make, and that nothing else moves when they do.
@Suite struct ICalComponentEditTests {
    @Test func anUntouchedEventIsWrittenBackAsItWas() throws {
        #expect(try calendar(invitation).serialized() == invitation)
    }

    @Test func aReplyChangesOnlyTheAttendee() throws {
        var root = try calendar(invitation)
        let index = try #require(root.components[0].properties.firstIndex { $0.name == "attendee" })
        root.components[0].properties[index].setParameter("partstat", "ACCEPTED")
        root.components[0].properties[index].removeParameter("rsvp")
        let expected = invitation.replacing("PARTSTAT=NEEDS-ACTION;RSVP=TRUE", with: "PARTSTAT=ACCEPTED")
        #expect(root.serialized() == expected)
    }

    @Test func aNewTitleIsEscapedAndAddedAtTheEnd() throws {
        var event = ICalComponent(name: "VEVENT")
        event.properties.append(ICalProperty(name: "uid", text: "one"))
        event.properties.append(ICalProperty(name: "summary", text: "Old"))
        event.properties.append(ICalProperty(name: "location", text: "Here"))
        event.removeProperties(named: "summary")
        event.properties.append(ICalProperty(name: "SUMMARY", text: "a,b;c\\d\nBEGIN:VEVENT"))
        #expect(
            event.serialized()
                == text(
                    "BEGIN:VEVENT", "UID:one", "LOCATION:Here", "SUMMARY:a\\,b\\;c\\\\d\\nBEGIN:VEVENT",
                    "END:VEVENT"))
    }

    @Test func datesSayTheirTypeOnlyWhenItIsNotTheDefault() throws {
        var event = ICalComponent(name: "vevent")
        var start = try ICalProperty(name: "dtstart", type: "date-time", valueTexts: ["20261203T090000"])
        start.setParameter("TZID", "Europe/London")
        event.properties = [
            start,
            try ICalProperty(name: "dtend", type: "date", valueTexts: ["20261204"]),
            try ICalProperty(name: "exdate", type: "date", valueTexts: ["20261210", "20261217"]),
            try ICalProperty(name: "rrule", type: "recur", valueTexts: ["FREQ=DAILY;UNTIL=20270101"]),
            try ICalProperty(name: "sequence", type: "integer", valueTexts: ["2"]),
        ]
        #expect(
            event.serialized()
                == text(
                    "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261203T090000", "DTEND;VALUE=DATE:20261204",
                    "EXDATE;VALUE=DATE:20261210,20261217", "RRULE:FREQ=DAILY;UNTIL=20270101", "SEQUENCE:2",
                    "END:VEVENT"))
    }

    @Test func updatingAValueKeepsItsPlaceAndParameters() throws {
        var event = try calendar(
            text("BEGIN:VEVENT", "DTSTAMP;X-A=1:20260101T000000Z", "UID:one", "END:VEVENT"))
        event.updateValue(
            with: try ICalProperty(name: "dtstamp", type: "date-time", valueTexts: ["20261203T090000Z"]))
        event.updateValue(with: try ICalProperty(name: "sequence", type: "integer", valueTexts: ["1"]))
        #expect(
            event.serialized()
                == text(
                    "BEGIN:VEVENT", "DTSTAMP;X-A=1:20261203T090000Z", "UID:one", "SEQUENCE:1", "END:VEVENT"))
    }

    @Test func aBadRecurrenceRuleIsRefused() {
        for rule in ["FREQ=daily", "FREQ=DAILY;BYDAY=XX", "FREQ=DAILY;BYHOUR=24", "FREQ=DAILY;COUNT"] {
            #expect(throws: ICalParseError.invalidRecurrence) {
                try ICalProperty(name: "rrule", type: "recur", valueTexts: [rule])
            }
        }
    }
}

@Suite struct ICalPropertyReadingTests {
    private func property(_ line: String, in component: String = "VEVENT") throws -> ICalProperty {
        let parsed = try calendar(text("BEGIN:\(component)", line, "END:\(component)"))
        return try #require(parsed.properties.first)
    }

    @Test(arguments: [
        ("DTSTART;TZID=Europe/London:20261203T090000", "date-time", ["20261203T090000"]),
        ("DTSTART;VALUE=DATE:20261203", "date", ["20261203"]),
        ("RDATE:20261203,20261204", "date", ["20261203", "20261204"]),
        ("RDATE;VALUE=PERIOD:20261203T090000Z/PT1H", "period", ["20261203T090000Z/PT1H"]),
        ("TRIGGER;RELATED=END:-PT15M", "duration", ["-PT15M"]),
        ("TZOFFSETTO:+0100", "utc-offset", ["+0100"]),
        (
            "RRULE:FREQ=DAILY;BYMONTHDAY=+3,3x,-1;INTERVAL=0", "recur",
            ["FREQ=DAILY;BYMONTHDAY=3,-1;INTERVAL=1"]
        ),
        ("CATEGORIES:Work\\, mostly,Fun", "text", ["Work, mostly", "Fun"]),
        ("X-FOO:a\\,b", "unknown", ["a\\,b"]),
        // As ical.js does: cut up by position, and refused only when read as a date.
        ("DTSTART:20261203", "date-time", ["2026-12-03T::"]),
        ("RRULE:FREQ=DAILY;", "recur", ["FREQ=DAILY;=undefined"]),
    ])
    func valueTexts(line: String, type: String, texts: [String]) throws {
        let property = try property(line)
        #expect(property.type == type)
        #expect(property.valueTexts == texts)
    }

    @Test func contactValues() throws {
        let card = try calendar(
            text(
                "BEGIN:VCARD", "VERSION:3.0", "N:Doe;Jane;Q,R;;", "ORG:Acme",
                "TEL;type=CELL;type=pref:+44 7700",
                "item1.X-ABLabel:_$!<Other>!$_", "BDAY:20000229", "END:VCARD"))
        #expect(
            card.firstProperty("n")?.values == [
                .list([.text("Doe"), .text("Jane"), .list([.text("Q"), .text("R")]), .text(""), .text("")])
            ])
        #expect(card.firstProperty("org")?.values == [.text("Acme")])
        #expect(card.firstProperty("tel")?.parameterValues("type") == ["CELL", "pref"])
        #expect(card.firstProperty("x-ablabel")?.parameter("group") == "item1")
        #expect(card.firstProperty("bday")?.text == "2000-02-29")
    }
}

/// Feeds and invitations are written by strangers, so no input may crash the server or hold it up.
@Suite struct HostileInputTests {
    @Test func deepNestingIsRefused() throws {
        let deep = String(repeating: "BEGIN:X\r\n", count: 100_000)
        #expect(throws: ICalParseError.nestingTooDeep) { try ICalComponent.parse(deep) }
        let allowed = 64
        let nested =
            String(repeating: "BEGIN:X\r\n", count: allowed) + String(repeating: "END:X\r\n", count: allowed)
        #expect(try calendar(nested).serialized() == nested)
    }

    @Test func combiningMarksDoNotHideDelimiters() throws {
        let line = "item1.\u{301}X-FOO:\u{301}value"
        let card = try calendar(text("BEGIN:VCARD", "VERSION:3.0", line, "END:VCARD"))
        #expect(card.properties[1].parameter("group") == "item1")
        #expect(card.properties[1].text == "\u{301}value")
        let raw = ContentLine(raw: "NOTE:\u{301}a;\u{301}b")
        #expect(raw.name == "NOTE")
        #expect(raw.value == "\u{301}a;\u{301}b")
        #expect(VCardText.splitStructured(raw.value).count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func longLinesTakeReasonableTime() throws {
        let parameters = String(repeating: ";A=1", count: 20_000)
        #expect(throws: ICalParseError.invalidLine) {
            try ICalComponent.parse(text("BEGIN:VEVENT", "X-A\(parameters):1", "END:VEVENT"))
        }
        let rule = (0..<10_000).map { "X\($0)=1" }.joined(separator: ";")
        #expect(try calendar(text("BEGIN:VEVENT", "RRULE:\(rule)", "END:VEVENT")).properties.count == 1)
        let folded = String(repeating: "\r\n x", count: 20_000)
        #expect(try calendar(text("BEGIN:VEVENT", "ATTACH:\(folded)", "END:VEVENT")).properties.count == 1)
    }

    @Test func errorsSayNothingAboutTheContent() {
        #expect {
            try ICalComponent.parse(text("BEGIN:VEVENT", "secret words", "END:VEVENT"))
        } throws: { !"\($0)".contains("secret") }
    }

    @Test func brokenDocumentsAreRefused() throws {
        for broken in [
            text("SUMMARY:x"), text("BEGIN:VEVENT"), text("BEGIN:VEVENT", "SUMMARY", "END:VEVENT"),
        ] {
            #expect(throws: ICalParseError.self) { try ICalComponent.parse(broken) }
        }
        #expect(try ICalComponent.parse("").isEmpty)
    }
}
