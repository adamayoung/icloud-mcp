import Foundation
import ICloudCalendar
import ICloudCore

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
    },
    Operation("calendar.edit") { (input: EditInput) in EditOutput(outcome: input.outcome()) },
]

/// `calendar.edit` of `test/parity/calendarEdit.ts`.
private struct EditInput: Decodable {
    var change: String
    var ics: String?
    var fields: Fields?
    var recurrenceId: String?
    var reply: String?
    var zone: String
    var now: String

    /// The caller's fields, where `null` clears and a missing key leaves alone.
    struct Fields: Decodable {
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

        enum Keys: String, CodingKey {
            case title, start, end, allDay, timeZone, location, description, availability, alarmMinutesBefore
            case recurrenceRule
        }

        init() {}

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            func change(_ key: Keys) throws -> Change<String> {
                guard container.contains(key) else { return .keep }
                return try container.decodeNil(forKey: key)
                    ? .clear : .set(container.decode(String.self, forKey: key))
            }
            title = try container.decodeIfPresent(String.self, forKey: .title)
            start = try container.decodeIfPresent(String.self, forKey: .start)
            end = try container.decodeIfPresent(String.self, forKey: .end)
            allDay = try container.decodeIfPresent(Bool.self, forKey: .allDay)
            timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
            location = try change(.location)
            description = try change(.description)
            availability = try container.decodeIfPresent(String.self, forKey: .availability).flatMap(
                EventAvailability.init(rawValue:))
            alarmMinutesBefore = try container.decodeIfPresent([Int].self, forKey: .alarmMinutesBefore)
            recurrenceRule = try change(.recurrenceRule)
        }
    }

    /// Nil when there is no such event.
    func outcome() -> EventEdits.Outcome? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let at = formatter.date(from: now) else { return .failed }
        let fields = fields ?? Fields()
        let ics = ics ?? ""
        let edit: EventEdits.Edit
        switch change {
        case "create":
            guard let title = fields.title, let start = fields.start else { return .failed }
            func value(_ change: Change<String>) -> String? {
                if case .set(let value) = change { value } else { nil }
            }
            edit = .create(
                NewEvent(
                    title: title, start: start, end: fields.end, allDay: fields.allDay,
                    timeZone: fields.timeZone,
                    location: value(fields.location), description: value(fields.description),
                    availability: fields.availability, alarmMinutesBefore: fields.alarmMinutesBefore,
                    recurrenceRule: value(fields.recurrenceRule)),
                uid: "NEW-1", productID: "-//icloud-mcp//0.1.0//EN")
        case "cancel": edit = .cancel(recurrenceID: recurrenceId ?? "")
        case "reply":
            edit = .reply(
                InvitationReply(rawValue: reply ?? "accepted") ?? .accepted, recurrenceID: recurrenceId,
                me: ["me@example.com"])
        default:
            let source = EventSource(
                id: EventID(rawValue: "home/event.ics"), calendarID: "home", calendarName: "Home")
            guard
                let current = EventReader.find(
                    ics, source: source, recurrenceID: recurrenceId, format: EventFormat(rangeTimeZone: zone))
            else { return nil }
            edit = .update(
                EventChanges(
                    title: fields.title, start: fields.start, end: fields.end, allDay: fields.allDay,
                    timeZone: fields.timeZone, location: fields.location, description: fields.description,
                    availability: fields.availability, alarmMinutesBefore: fields.alarmMinutesBefore,
                    recurrenceRule: fields.recurrenceRule),
                recurrenceID: recurrenceId, current: current)
        }
        // The TypeScript answer names its tool here. This runner sits below the tools, so it says so itself.
        var advice = CalendarAdvice.plain
        advice.findOccurrence = "Use the recurrenceId from calendar_list_events."
        return EventEdits.apply(
            edit, to: ics, defaultZone: zone, floatingZone: zone, now: at, advice: advice)
    }
}

private struct EditOutput: Encodable {
    var outcome: EventEdits.Outcome?

    enum Keys: String, CodingKey {
        case ics, keptOccurrences, refused, missing, error
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch outcome {
        case nil: try container.encode(true, forKey: .missing)
        case .failed: try container.encode(true, forKey: .error)
        case .refused(let message): try container.encode(message, forKey: .refused)
        case .resource(let ics, let kept):
            if let ics {
                try container.encode(ics, forKey: .ics)
            } else {
                try container.encodeNil(forKey: .ics)
            }
            if let kept {
                try container.encode(
                    kept.map { Kept(recurrenceId: $0.recurrenceID, keeps: $0.keeps) },
                    forKey: .keptOccurrences)
            }
        }
    }

    struct Kept: Encodable {
        var recurrenceId: String
        var keeps: [String]
    }
}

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
