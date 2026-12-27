import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import TestSupport
import Testing

@testable import ICloudCalendar

private struct NoFeeds: FeedTransport {
    func get(_ url: URL, limits: FeedLimits) async throws(CalendarFeedError) -> FeedResponse {
        FeedResponse(status: 404)
    }
}

/// The calendar parts of `test/calendar/caldav.test.ts`, and what the account tools ask for.
@Suite struct CalDAVCalendarTests {
    static func reader(_ home: FakeCalendarHome) throws -> any CalendarReading {
        ICloudCalendarProvider(transport: home.iCloud, feeds: NoFeeds()).reader(
            for: try FakeICloud.credentials())
    }

    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: RepoPaths.fixtures.appending(path: "ical/\(name).ics"), encoding: .utf8)
    }

    @Test func listsCalendarsWithCleanMetadata() async throws {
        let home = FakeCalendarHome()
        let calendars = try await Self.reader(home).calendars()
        #expect(calendars.map(\.id) == ["home", "ABC-DEF", "tasks"])
        #expect(
            calendars.first
                == CalendarCollection(
                    id: "home", displayName: "Home", description: "Family stuff", color: "#34AADC",
                    timeZone: "Europe/London", components: ["VEVENT"], readOnly: false,
                    syncToken: "home-token-1"))
        #expect(calendars[1].displayName == "Shared & Work")
        #expect(calendars[1].readOnly)
        #expect(calendars.map(\.holdsEvents) == [true, true, false])
        #expect(Set(home.requests.map(\.method)) == ["PROPFIND"])
        #expect(home.requests.allSatisfy { $0.headers["Authorization"] == FakeICloud.authorization })
    }

    @Test func listsASubscribedCalendarWithItsFeedHidden() async throws {
        let home = FakeCalendarHome(subscription: .listed(feed: FakeCalendarHome.feedAddress))
        let subscribed = try #require(try await Self.reader(home).calendars().last)
        #expect(subscribed.id == "sub-1234")
        #expect(subscribed.readOnly)
        #expect(subscribed.syncToken == nil)
        #expect(subscribed.subscription?.feed?.href == FakeCalendarHome.feedAddress)
        #expect(!"\(subscribed)".contains("s3cr3t"))

        let bare = try #require(
            try await Self.reader(FakeCalendarHome(subscription: .listed(feed: nil))).calendars().last)
        #expect(bare.subscription == CalendarCollection.Subscription(feed: nil))
    }

    @Test func readsColoursAndZonesAsTheTypeScriptServerDoes() {
        #expect(CalendarProperties.color("#34aadcff") == "#34AADC")
        #expect(CalendarProperties.color(" 34AADC ") == "#34AADC")
        #expect(CalendarProperties.color("red") == nil)
        #expect(CalendarProperties.color("#34AADCF") == nil)
        #expect(
            CalendarProperties.timeZone("BEGIN:VCALENDAR\r\nX-WR-TIMEZONE: Europe/Paris \r\nEND:VCALENDAR")
                == "Europe/Paris")
        #expect(
            CalendarProperties.timeZone(
                "BEGIN:VTIMEZONE\nTZID;X=1:America/New_York\nTZID:Other\nEND:VTIMEZONE")
                == "America/New_York")
        #expect(CalendarProperties.timeZone("BEGIN:VCALENDAR\nEND:VCALENDAR") == nil)
        #expect(CalendarProperties.timeZone(nil) == nil)
    }

    @Test func readsTheOwnersNameAndAddressesPreferredFirst() async throws {
        let owner = try await Self.reader(FakeCalendarHome()).principal()
        #expect(
            owner
                == CalendarPrincipal(displayName: "Adam Example", emails: ["me@icloud.com", "other@me.com"]))
    }

    @Test func reportsWhatChangedSinceASyncToken() async throws {
        let sync: FakeICloud.Route = { request in
            let body = FakeICloud.body(request)
            guard request.method == "REPORT", body.contains("sync-collection") else { return nil }
            if body.contains("<d:sync-token>old</d:sync-token>") { return DAVResponse(status: 403) }
            return FakeICloud.xml(
                FakeICloud.multistatus(
                    FakeCalendarHome.response("/123456/calendars/home/", "<getetag>\"c\"</getetag>")
                        + FakeCalendarHome.response(
                            "/123456/calendars/home/single.ics", "<getetag>\"e2\"</getetag>")
                        + FakeCalendarHome.response(
                            "/123456/calendars/home/weekly.ics", "<getetag>\"e3\"</getetag>")
                        + "<response><href>/123456/calendars/home/gone.ics</href>"
                        + "<status>HTTP/1.1 404 Not Found</status></response>"
                        + "<sync-token>home-token-2</sync-token>"))
        }
        let home = FakeCalendarHome(
            [
                "home/single.ics": try Self.fixture("single-event"),
                "home/weekly.ics": try Self.fixture("weekly-event"),
            ], routes: [sync])
        let reader = try Self.reader(home)

        let changes = try await reader.changes(
            in: "home", since: "home-token-1", limit: 1, displayTimeZone: "Europe/London")
        guard case .changes(let token, let changed, let changedCount, let removed) = changes else {
            Issue.record("expected changes")
            return
        }
        #expect(token == "home-token-2")
        // Only `limit` events are read, but every change is counted.
        #expect(changed.map(\.event.summary.id.rawValue) == ["home/single.ics"])
        #expect(changed.first?.event.summary.time.start == "2026-12-03T14:00:00+00:00")
        #expect(changed.first?.version == "\"etag-1\"")
        #expect(changedCount == 2)
        #expect(removed == [EventID(rawValue: "home/gone.ics")])

        #expect(
            try await reader.changes(in: "home", since: "old", limit: 5, displayTimeZone: nil) == .expired)
        #expect(Set(home.requests.map(\.method)) == ["PROPFIND", "REPORT"])
    }

    @Test func checksTheConnectionStepByStep() async throws {
        let diagnosis = try await Self.reader(
            FakeCalendarHome(subscription: .listed(feed: nil))
        ).diagnose()
        #expect(diagnosis.ok)
        #expect(diagnosis.host == "caldav.icloud.com")
        #expect(diagnosis.homeHost == "p42-caldav.icloud.com")
        #expect(diagnosis.steps.map(\.step) == ["find principal", "find calendar home", "list calendars"])
        #expect(diagnosis.steps.last?.detail == "3 calendars (1 subscribed, 0 with a feed address)")

        let rejected = try await Self.reader(FakeCalendarHome(routes: [{ _ in DAVResponse(status: 401) }]))
            .diagnose()
        #expect(!rejected.ok)
        #expect(rejected.steps.map(\.step) == ["find principal"])
        #expect(rejected.steps.first?.credentialsRejected == true)
    }

    @Test func planningReadsAndOnlyCommittingWrites() async throws {
        let home = FakeCalendarHome(["home/single.ics": try Self.fixture("utc-event")])
        let writer = ICloudCalendarProvider(transport: home.iCloud, feeds: NoFeeds()).writer(
            for: try FakeICloud.credentials())
        let id = EventID(rawValue: "home/single.ics")
        let plan = try await writer.planDelete(id, recurrenceID: nil, options: EventWriteOptions())
        #expect(plan.kind == .delete)
        #expect(plan.version == "\"etag-1\"")
        #expect(plan == (try await writer.planDelete(id, recurrenceID: nil, options: EventWriteOptions())))
        #expect(home.writes.isEmpty)

        // A plan made against a version that is no longer the stored one is not written.
        var stale = plan
        stale.version = "\"etag-0\""
        await #expect(throws: ICloudError.self) { try await writer.commit(stale) }
        #expect(home["home/single.ics"] != nil)

        _ = try await writer.commit(plan)
        #expect(home.writes.map(\.method) == ["DELETE", "DELETE"])
        #expect(home["home/single.ics"] == nil)
    }

    @Test func refusesWritesOutsideTheCallersWritableCalendars() async throws {
        let home = FakeCalendarHome(subscription: .listed(feed: FakeCalendarHome.feedAddress))
        let writer = ICloudCalendarProvider(transport: home.iCloud, feeds: NoFeeds()).writer(
            for: try FakeICloud.credentials())
        for id in ["ABC-DEF/away.ics", "sub-1234/x.ics", "../x.ics", "home/../x.ics", "nope/x.ics"] {
            await #expect(throws: ICloudError.self) {
                try await writer.planDelete(
                    EventID(rawValue: id), recurrenceID: nil, options: EventWriteOptions())
            }
        }
        #expect(home.writes.isEmpty)
    }

    @Test func readsBase64AsNodeDoes() {
        #expect(CalDAVCalendar.decode(base64: "aGVsbG8=") == Data("hello".utf8))
        #expect(CalDAVCalendar.decode(base64: "aGVs\r\n bG8") == Data("hello".utf8))
        #expect(CalDAVCalendar.decode(base64: "") == Data())
    }
}
