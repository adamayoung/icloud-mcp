import Foundation
import ICloudCalendar

/// The calendar operations of `test/parity/recurrence.ts`.
let calendarOperations: [Operation] = [
    Operation("calendar.expand") { (input: ExpandInput) in
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let start = formatter.date(from: input.start), let end = formatter.date(from: input.end),
            start < end
        else { throw BadInput() }
        let result = EventReader.expand(
            input.ics,
            source: EventSource(
                id: EventID(rawValue: "home/event.ics"), calendarID: "home", calendarName: "Home"),
            range: start..<end,
            format: EventFormat(displayTimeZone: input.displayTimeZone, rangeTimeZone: input.rangeTimeZone)
        )
        return ExpandOutput(events: result.events.map(ExpandedJSON.init), unreadable: result.unreadable)
    }
]

private struct BadInput: Error {}

private struct ExpandInput: Decodable {
    var ics: String
    var start: String
    var end: String
    var rangeTimeZone: String
    var displayTimeZone: String?
}

/// Nulls are written out: the runner tells `null` from a missing key.
private struct ExpandOutput: Encodable {
    var events: [ExpandedJSON]
    var unreadable: [String?]

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(events, forKey: .events)
        var titles = container.nestedUnkeyedContainer(forKey: .unreadable)
        for title in unreadable {
            if let title { try titles.encode(title) } else { try titles.encodeNil() }
        }
    }

    enum Keys: String, CodingKey {
        case events, unreadable
    }
}

/// An expanded event as the TypeScript `ExpandedEvent` goes through JSON.
private struct ExpandedJSON: Encodable {
    let item: ExpandedEvent

    init(_ item: ExpandedEvent) {
        self.item = item
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static func put(_ value: String?, _ name: String, in container: inout KeyedEncodingContainer<Key>)
        throws
    {
        if let value {
            try container.encode(value, forKey: Key(name))
        } else {
            try container.encodeNil(forKey: Key(name))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        var event = container.nestedContainer(keyedBy: Key.self, forKey: Key("event"))
        let summary = item.event
        try event.encode(summary.id.rawValue, forKey: Key("id"))
        try event.encode(summary.calendarID, forKey: Key("calendarId"))
        try Self.put(summary.calendarName, "calendarName", in: &event)
        try Self.put(summary.uid, "uid", in: &event)
        try Self.put(summary.recurrenceID, "recurrenceId", in: &event)
        try event.encode(summary.recurring, forKey: Key("recurring"))
        try Self.put(summary.title, "title", in: &event)
        try event.encode(summary.time.start, forKey: Key("start"))
        try event.encode(summary.time.end, forKey: Key("end"))
        try event.encode(summary.time.allDay, forKey: Key("allDay"))
        try Self.put(summary.time.timeZone, "timeZone", in: &event)
        try Self.put(summary.location, "location", in: &event)
        try Self.put(summary.status, "status", in: &event)
        try Self.put(summary.myResponse, "myResponse", in: &event)

        try container.encode(Self.milliseconds(item.start), forKey: Key("startEpoch"))
        try container.encode(Self.milliseconds(item.end), forKey: Key("endEpoch"))
        try container.encode(item.busy, forKey: Key("busy"))

        var attendance = container.nestedContainer(keyedBy: Key.self, forKey: Key("attendance"))
        try Self.put(item.attendance.organizer, "organizer", in: &attendance)
        var attendees = attendance.nestedUnkeyedContainer(forKey: Key("attendees"))
        for reply in item.attendance.attendees {
            try attendees.encode(["email": reply.email, "status": reply.status])
        }
        try Self.put(item.attendance.feedOwner, "feedOwner", in: &attendance)
    }

    private static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded(.down))
    }
}
