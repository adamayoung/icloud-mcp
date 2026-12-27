import Foundation
import ICloudCalendar
import ICloudCore
import Testing

/// Written outside the module, as tool tests and the real client will be.
struct FakeCalendar: CalendarWriting {
    static let id = EventID(rawValue: "home/event.ics")
    static let time = EventTime(start: "2026-01-05", end: "2026-01-06", allDay: true)

    func principal() async throws -> CalendarPrincipal {
        CalendarPrincipal(displayName: nil, emails: ["you@icloud.com"])
    }

    func calendars() async throws -> [CalendarCollection] {
        [
            CalendarCollection(
                id: "home", displayName: "Home", components: ["VEVENT"], readOnly: false),
            CalendarCollection(
                id: "tasks", displayName: "Reminders", components: ["VTODO"], readOnly: false),
        ]
    }

    func events(_ query: EventQuery) async throws -> EventListing { EventListing(events: []) }

    func event(_ id: EventID, recurrenceID: String?, options: EventReadOptions) async throws -> EventRecord {
        throw ICloudError.notFound("No event with that id")
    }

    func attachment(
        _ index: Int, of id: EventID, recurrenceID: String?, options: EventReadOptions, maxBytes: Int
    ) async throws -> EventAttachmentContent {
        throw ICloudError.notFound("The event has no attachment \(index)")
    }

    func changes(
        in calendarID: String, since syncToken: String, limit: Int, displayTimeZone: String?
    ) async throws -> CalendarChanges {
        .expired
    }

    func diagnose() async -> DAVDiagnosis { DAVDiagnosis(ok: true, host: "caldav.icloud.com", steps: []) }

    func planCreate(
        _ event: NewEvent, in calendarID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        let view = EventView(
            title: event.title, time: Self.time, availability: .busy, alarms: [], recurrenceRule: nil)
        return PlannedEventWrite(kind: .create, id: Self.id, after: view, iCalendar: "BEGIN:VCALENDAR")
    }

    func planUpdate(
        _ id: EventID, recurrenceID: String?, changes: EventChanges, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        throw ICloudError.refused("This calendar is read-only")
    }

    func planDelete(
        _ id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        PlannedEventWrite(
            kind: .delete, id: id, version: "\"1\"",
            notifies: [EventPerson(name: "Sam", email: "sam@example.com")])
    }

    func planReply(
        _ reply: InvitationReply, to id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        PlannedEventWrite(kind: .reply, id: id, version: "\"1\"", changed: ["myResponse"])
    }

    func commit(_ plan: PlannedEventWrite) async throws -> EventWriteResult {
        guard plan.version != "stale" else {
            throw ICloudError.changedSincePreview("The event changed since the preview")
        }
        return EventWriteResult(id: plan.id, version: plan.kind == .delete ? nil : "\"2\"")
    }
}

struct FakeCalendarProvider: CalendarProviding {
    func reader(for credentials: AppleCredentials) -> any CalendarReading { FakeCalendar() }
    func writer(for credentials: AppleCredentials) -> any CalendarWriting { FakeCalendar() }
}

@Suite struct CalendarAPITests {
    let options = EventWriteOptions(defaultTimeZone: "Europe/London")

    func writer() throws -> any CalendarWriting {
        FakeCalendarProvider().writer(
            for: try AppleCredentials(appleID: "you@icloud.com", appPassword: "secret"))
    }

    @Test func planningTwiceGivesAnEqualPlan() async throws {
        let calendar = try writer()
        let event = NewEvent(title: "Dentist", start: "2026-01-05")
        let first = try await calendar.planCreate(event, in: nil, options: options)
        #expect(first == (try await calendar.planCreate(event, in: nil, options: options)))
        #expect(try await calendar.commit(first).version == "\"2\"")
    }

    @Test func aStalePlanIsNotWritten() async throws {
        let calendar = try writer()
        var plan = try await calendar.planDelete(FakeCalendar.id, recurrenceID: nil, options: options)
        #expect(plan.notifies.map(\.email) == ["sam@example.com"])
        plan.version = "stale"
        await #expect(throws: ICloudError.self) { try await calendar.commit(plan) }
    }

    @Test func onlyCalendarsWithEventsHoldEvents() async throws {
        let calendars = try await writer().calendars()
        #expect(calendars.filter(\.holdsEvents).map(\.id) == ["home"])
    }

    @Test func aFeedAddressNeverShowsAsText() throws {
        let feed = FeedURL(try #require(URL(string: "https://example.com/feed/SECRET-TOKEN.ics")))
        var dumped = ""
        dump(CalendarCollection.Subscription(feed: feed), to: &dumped)
        for text in ["\(feed)", String(reflecting: feed), dumped, "\(Optional(feed) as Any)"] {
            #expect(!text.contains("SECRET-TOKEN"), "\(text)")
        }
        #expect(feed.url.absoluteString.hasSuffix("SECRET-TOKEN.ics"))
    }

    @Test func eventChangesKeepEverythingByDefault() {
        let changes = EventChanges()
        #expect(changes.location.isKeep && changes.recurrenceRule.isKeep && changes.title == nil)
    }
}
