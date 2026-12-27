import DAVKit
import DAVTestSupport
import Foundation
import JSONKit
import MCPToolKit
import Testing
import ToolTestSupport

@testable import CalendarTools

extension ToolOutput {
    var preview: JSON? { structured?["preview"] }
}

/// The checks of `test/calendar/writeTools.test.ts` that matter most: nothing is written without a
/// confirmed preview, a write is one conditional PUT or DELETE inside the caller's own calendars,
/// and other people's invitations and read-only calendars are left alone.
@Suite struct CalendarWriteToolTests {
    static func invitation(organizer: String, partstat: String = "NEEDS-ACTION") -> String {
        [
            "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Apple Inc.//iCloud//EN", "BEGIN:VEVENT",
            "UID:invite-1",
            "DTSTAMP:20261101T120000Z", "DTSTART:20261210T100000Z", "DTEND:20261210T110000Z",
            "SUMMARY:Design review", "DESCRIPTION:Secret plans", "ORGANIZER;CN=Jo Bloggs:mailto:\(organizer)",
            "ATTENDEE;PARTSTAT=\(partstat);RSVP=TRUE:mailto:me@icloud.com",
            "ATTENDEE;CN=Alex;PARTSTAT=ACCEPTED:mailto:alex@example.com", "END:VEVENT", "END:VCALENDAR",
        ].joined(separator: "\r\n")
    }

    /// The usual events, and one in `home` with no attendees.
    static func events() throws -> [String: String] {
        try Setup.usual().merging(["home/plain.ics": try Setup.fixture("utc-event")]) { $1 }
    }

    static func setup() throws -> Setup { Setup(try events()) }

    static func body(_ request: DAVRequest?) -> String { request.map(FakeICloud.body) ?? "" }

    @Test(arguments: [
        "calendar_create_event", "calendar_update_event", "calendar_delete_event",
        "calendar_respond_to_invitation",
    ])
    func isListedAsTheTypeScriptServerListsIt(name: String) throws {
        let tool = try #require(Setup().tester.registry.tools.first { $0.name == name })
        #expect(.object(tool.listing) == (try GoldenTools.listing(of: name)))
        #expect(tool.listing["annotations"]?["readOnlyHint"] == false)
    }

    // MARK: Create

    static let lunch: JSONObject = [
        "calendarId": "home", "title": "Lunch", "start": "2026-12-15T12:30", "location": "Café",
        "description": "Bring the secret plans", "alarmMinutesBefore": [15],
    ]

    @Test func createsAnEventOnlyAfterAConfirmedPreview() async throws {
        let setup = try Self.setup()
        let preview = try await setup.call("calendar_create_event", Self.lunch)
        #expect(preview.structured?["status"] == "preview")
        #expect(preview.preview?["action"] == "create")
        #expect(preview.preview?["calendar"] == ["id": "home", "name": "Home"])
        #expect(preview.preview?["event"]?["start"] == "2026-12-15T12:30:00+00:00")
        #expect(preview.preview?["event"]?["end"] == "2026-12-15T13:30:00+00:00")
        #expect(preview.preview?["event"]?["timeZone"] == "Europe/London")
        #expect(setup.home.writes.isEmpty)

        var confirmed = Self.lunch
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let done = try await setup.call("calendar_create_event", confirmed)
        #expect(done.structured?["status"] == "done")
        #expect(done.structured?["created"]?["id"] == "home/NEW-UID-1.ics")
        let put = try #require(setup.home.writes.first)
        #expect(setup.home.writes.count == 1)
        #expect(put.method == "PUT")
        #expect(put.url.absoluteString == FakeCalendarHome.home + "home/NEW-UID-1.ics")
        #expect(put.headers["If-None-Match"] == "*")
        #expect(put.headers["Authorization"] == FakeICloud.authorization)
        let sent = Self.body(put)
        #expect(sent.contains("SUMMARY:Lunch\r\n"))
        #expect(sent.contains("DTSTART;TZID=Europe/London:20261215T123000\r\n"))
        #expect(sent.contains("BEGIN:VTIMEZONE\r\nTZID:Europe/London\r\n"))
        #expect(sent.contains("TRIGGER:-PT15M\r\n"))
        // A new event never has attendees, so creating one emails nobody.
        #expect(!sent.contains("ATTENDEE"))
        #expect(!sent.contains("ORGANIZER"))

        // The token works once.
        let again = try await setup.call("calendar_create_event", confirmed)
        #expect(again.isError)
        #expect(again.text.contains("already been used"))
        #expect(setup.home.writes.count == 1)

        // The audit line has labels, not content.
        #expect(setup.tester.audits.count == 1)
        let audit = try #require(setup.tester.audits.first)
        #expect(audit["tool"] == "calendar_create_event")
        #expect(audit["outcome"] == "done")
        #expect(
            audit["target"] == [
                "calendarId": "home", "title": "Lunch", "start": "2026-12-15T12:30:00+00:00",
                "eventId": "home/NEW-UID-1.ics",
            ])
        let log = setup.tester.logged.joined()
        #expect(!log.contains("secret plans"))
        #expect(!log.contains("Café"))
        #expect(!setup.tester.logHoldsCredentials)
    }

    @Test func createsAnAllDayEventFromADate() async throws {
        let setup = try Self.setup()
        let (preview, done) = try await setup.tester.confirm(
            "calendar_create_event", ["calendarId": "home", "title": "Trip", "start": "2026-12-20"])
        #expect(preview.preview?["event"]?["allDay"] == true)
        #expect(preview.preview?["event"]?["end"] == "2026-12-21")
        #expect(preview.preview?["event"]?["availability"] == "free")
        #expect(done.structured?["status"] == "done")
        #expect(Self.body(setup.home.writes.first).contains("DTSTART;VALUE=DATE:20261220\r\n"))
    }

    @Test(arguments: [
        ("ABC-DEF", "Shared & Work is read-only for you, so its events can’t be changed."),
        ("sub-1234", "Google Work is a subscribed calendar, which is read-only here."),
        ("tasks", "No calendar with id tasks."),
        ("nope", "No calendar with id nope."),
    ])
    func refusesToCreateWhereEventsCannotBeWritten(calendar: String, message: String) async throws {
        let setup = Setup(FakeCalendarHome(subscription: .listed(feed: FakeCalendarHome.feedAddress)))
        let output = try await setup.call(
            "calendar_create_event",
            ["calendarId": .string(calendar), "title": "Lunch", "start": "2026-12-15T12:30"])
        #expect(output.isError)
        #expect(output.text.contains(message))
        #expect(output.structured?["confirmToken"] == nil)
        #expect(setup.home.writes.isEmpty)
        #expect(setup.feeds.urls.isEmpty)
    }

    @Test(
        arguments: [
            (["title": "  ", "start": "2026-12-15T12:30"], "Input validation error"),
            (["title": "Lunch", "start": "next tuesday"], "start and end must be ISO 8601 date-times"),
            (
                ["title": "Lunch", "start": "2026-12-15T12:30", "end": "2026-12-15T11:00"],
                "end must be after start"
            ),
            (
                ["title": "Lunch", "start": "2026-12-15T12:30", "timeZone": "Mars/Olympus"],
                "Input validation error"
            ),
            (
                ["title": "Lunch", "start": "2026-12-15T12:30", "recurrenceRule": "FREQ=HOURLY"],
                "must repeat DAILY"
            ),
            (
                ["title": "Lunch", "start": "2026-12-15T12:30", "alarmMinutesBefore": [-5]],
                "Input validation error"
            ),
        ] as [(JSONObject, String)])
    func refusesBadNewEvents(arguments: JSONObject, message: String) async throws {
        let setup = try Self.setup()
        let output = try await setup.call("calendar_create_event", arguments.merging(["calendarId": "home"]))
        #expect(output.isError)
        #expect(output.text.contains(message))
        #expect(setup.home.writes.isEmpty)
    }

    @Test func saysWhenACreateMayOrMayNotHaveBeenSaved() async throws {
        let setup = Setup(routes: [{ $0.method == "PUT" ? DAVResponse(status: 504) : nil }])
        let (_, done) = try await setup.tester.confirm("calendar_create_event", Self.lunch)
        #expect(done.isError)
        #expect(
            done.text.contains(
                "iCloud Calendar returned HTTP 504; the change may or may not have been saved."))
        #expect(
            done.text.contains("its id is home/NEW-UID-1.ics, and creating it again would add a second copy.")
        )
        #expect(setup.tester.audits.first?["outcome"] == "failed")
    }

    // MARK: Update

    static let rename: JSONObject = ["eventId": "home/plain.ics", "title": "Renamed", "location": "Room 9"]

    @Test func updatesAnEventAgainstTheVersionThePreviewRead() async throws {
        let setup = try Self.setup()
        let before = try #require(setup.home["home/plain.ics"])
        let preview = try await setup.call("calendar_update_event", Self.rename)
        #expect(preview.structured?["status"] == "preview")
        #expect(preview.preview?["action"] == "update")
        #expect(preview.preview?["scope"] == "event")
        #expect(preview.preview?["changes"]?["title"]?["to"] == "Renamed")
        #expect(preview.preview?["changes"]?["title"]?["from"] == "Call with Tokyo")
        #expect(preview.preview?["changes"]?["location"] == ["from": .null, "to": "Room 9"])
        #expect(preview.preview?["changes"]?.objectValue?.keys.sorted() == ["location", "title"])
        #expect(preview.preview?["version"] == "\"etag-1\"")
        #expect(preview.preview?["notifies"] == nil)
        #expect(setup.home.writes.isEmpty)
        #expect(setup.home["home/plain.ics"] == before)

        var confirmed = Self.rename
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let done = try await setup.call("calendar_update_event", confirmed)
        #expect(done.structured?["status"] == "done")
        #expect(done.structured?["updated"]?["title"] == "Renamed")
        let put = try #require(setup.home.writes.first)
        #expect(setup.home.writes.count == 1)
        #expect(put.method == "PUT")
        #expect(put.url.absoluteString == FakeCalendarHome.home + "home/plain.ics")
        #expect(put.headers["If-Match"] == "\"etag-1\"")
        #expect(put.headers["If-None-Match"] == nil)
        let sent = Self.body(put)
        #expect(sent.contains("SUMMARY:Renamed\r\n"))
        #expect(sent.contains("LOCATION:Room 9\r\n"))
        #expect(sent.contains("DTSTART:20261203T140000Z\r\n"))
        #expect(sent.contains("LAST-MODIFIED:20261203T120000Z\r\n"))

        let audit = try #require(setup.tester.audits.first)
        #expect(
            audit["target"] == [
                "eventId": "home/plain.ics", "recurrenceId": .null, "title": "Renamed",
                "fields": "title,location",
                "notified": 0,
            ])
    }

    @Test func aTokenForOtherArgumentsOrAnotherToolWritesNothing() async throws {
        let setup = try Self.setup()
        let token = try await setup.call("calendar_update_event", Self.rename).structured?["confirmToken"]

        let other = try await setup.call(
            "calendar_update_event",
            ["eventId": "home/plain.ics", "title": "Something else", "confirmToken": token])
        #expect(other.structured?["status"] == "changed")
        #expect(other.preview?["changes"]?["title"]?["to"] == "Something else")

        let otherTool = try await setup.call(
            "calendar_delete_event", ["eventId": "home/plain.ics", "confirmToken": token])
        #expect(otherTool.isError)
        #expect(otherTool.text.contains("not valid"))
        #expect(setup.home.writes.isEmpty)
        #expect(setup.tester.audits.isEmpty)
    }

    @Test func anEventChangedAfterThePreviewGetsANewPreview() async throws {
        let setup = try Self.setup()
        let preview = try await setup.call("calendar_update_event", Self.rename)
        let stored = try #require(setup.home["home/plain.ics"])
        setup.home["home/plain.ics"] = FakeCalendarHome.Event(data: stored.data, etag: "\"etag-9\"")

        var confirmed = Self.rename
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        let again = try await setup.call("calendar_update_event", confirmed)
        #expect(again.structured?["status"] == "changed")
        #expect(again.preview?["version"] == "\"etag-9\"")
        #expect(setup.home.writes.isEmpty)
    }

    @Test func aWriteICloudRefusesAsStaleIsReportedAndNotRetried() async throws {
        let setup = Setup(
            try Self.events(), routes: [{ $0.method == "PUT" ? DAVResponse(status: 412) : nil }])
        let (_, done) = try await setup.tester.confirm("calendar_update_event", Self.rename)
        #expect(done.isError)
        #expect(done.text.contains("The event changed in iCloud since the preview, so nothing was written."))
        #expect(setup.home.writes.count == 1)
        #expect(setup.tester.audits.first?["outcome"] == "failed")
    }

    @Test func changesOneOccurrenceOfASeriesAsAnOverride() async throws {
        let setup = try Self.setup()
        let listed = try await setup.call(
            "calendar_list_events", ["start": "2026-12-07", "end": "2026-12-08"])
        let occurrence = try #require(listed.events.first { $0["id"] == "home/weekly.ics" })
        let (preview, done) = try await setup.tester.confirm(
            "calendar_update_event",
            [
                "eventId": "home/weekly.ics", "recurrenceId": occurrence["recurrenceId"],
                "title": "Moved stand-up",
            ])
        #expect(preview.preview?["scope"] == "occurrence")
        #expect(done.structured?["status"] == "done")
        let sent = Self.body(setup.home.writes.first)
        #expect(sent.components(separatedBy: "BEGIN:VEVENT").count == 4)
        #expect(sent.contains("RECURRENCE-ID"))
        #expect(sent.contains("SUMMARY:Moved stand-up\r\n"))
    }

    @Test func refusesAnUpdateWithNothingToChangeOrThatChangesNothing() async throws {
        let setup = try Self.setup()
        let nothing = try await setup.call("calendar_update_event", ["eventId": "home/plain.ics"])
        #expect(nothing.text.contains("Nothing to change: pass at least one field to update."))
        let listed = try await setup.call("calendar_get_event", ["eventId": "home/plain.ics"])
        let same = try await setup.call(
            "calendar_update_event",
            ["eventId": "home/plain.ics", "title": listed.structured?["event"]?["title"]])
        #expect(same.isError)
        #expect(same.text.contains("That would not change anything."))
        let missing = try await setup.call(
            "calendar_update_event", ["eventId": "home/nope.ics", "title": "X"])
        #expect(missing.text.contains("No event with id home/nope.ics."))
        let outside = try await setup.call("calendar_update_event", ["eventId": "../x/y.ics", "title": "X"])
        #expect(outside.isError)
        let readOnly = try await setup.call(
            "calendar_update_event", ["eventId": "ABC-DEF/away.ics", "title": "X"])
        #expect(readOnly.text.contains("read-only for you"))
        #expect(setup.home.writes.isEmpty)
    }

    // MARK: Invitations

    @Test func listsWhoICloudEmailsWhenTheUserOrganisedTheEvent() async throws {
        let setup = Setup(["home/hosted.ics": Self.invitation(organizer: "other@me.com")])
        let (preview, done) = try await setup.tester.confirm(
            "calendar_update_event", ["eventId": "home/hosted.ics", "title": "Moved"])
        #expect(preview.preview?["notifies"]?["attendees"] == ["alex@example.com"])
        #expect(done.structured?["status"] == "done")
        #expect(setup.tester.audits.first?["target"]?["notified"] == 1)
        // Addresses are not labels: the audit line counts them.
        #expect(!setup.tester.logged.joined().contains("alex@example.com"))

        let deleting = try await setup.call("calendar_delete_event", ["eventId": "home/hosted.ics"])
        #expect(deleting.preview?["notifies"]?["attendees"] == ["alex@example.com"])
    }

    @Test func leavesOtherPeoplesInvitationsAloneExceptToAnswerThem() async throws {
        let setup = Setup(["home/invite.ics": Self.invitation(organizer: "jo@example.com")])
        let update = try await setup.call(
            "calendar_update_event", ["eventId": "home/invite.ics", "title": "Mine now"])
        #expect(update.isError)
        #expect(
            update.text.contains("This is an invitation from jo@example.com, so only they can change it."))
        let delete = try await setup.call("calendar_delete_event", ["eventId": "home/invite.ics"])
        #expect(delete.isError)
        #expect(delete.text.contains("so only they can delete it."))
        #expect(setup.home.writes.isEmpty)

        // Unless the address is the caller's own.
        let mine = try await setup.call(
            "calendar_update_event",
            ["eventId": "home/invite.ics", "title": "Mine now", "myEmails": ["JO@example.com"]])
        #expect(mine.structured?["status"] == "preview")
    }

    @Test func answersAnInvitation() async throws {
        let setup = Setup(["home/invite.ics": Self.invitation(organizer: "jo@example.com")])
        let arguments: JSONObject = ["eventId": "home/invite.ics", "response": "accepted"]
        let (preview, done) = try await setup.tester.confirm("calendar_respond_to_invitation", arguments)
        #expect(preview.preview?["from"] == "needs-action")
        #expect(preview.preview?["to"] == "accepted")
        #expect(preview.preview?["event"]?["organizer"] == ["name": "Jo Bloggs", "email": "jo@example.com"])
        #expect(preview.preview?["version"] == "\"etag-1\"")
        #expect(done.structured?["replied"]?["response"] == "accepted")
        let put = try #require(setup.home.writes.first)
        #expect(put.headers["If-Match"] == "\"etag-1\"")
        let sent = Self.body(put)
        #expect(sent.contains("ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@icloud.com\r\n"))
        // Nothing else about the invitation changes.
        #expect(sent.contains("ATTENDEE;CN=Alex;PARTSTAT=ACCEPTED:mailto:alex@example.com\r\n"))
        #expect(sent.contains("SUMMARY:Design review\r\n"))
        #expect(sent.contains("DTSTAMP:20261101T120000Z\r\n"))
        #expect(
            setup.tester.audits.first?["target"] == [
                "eventId": "home/invite.ics", "recurrenceId": .null, "scope": "event",
                "title": "Design review",
                "response": "accepted",
            ])
        #expect(!setup.tester.logged.joined().contains("Secret plans"))

        let again = try await setup.call("calendar_respond_to_invitation", arguments)
        #expect(again.text.contains("Your reply is already accepted."))
    }

    @Test func hasNothingToAnswerOnTheUsersOwnEvents() async throws {
        let setup = Setup([
            "home/plain.ics": try Setup.fixture("utc-event"),
            "home/hosted.ics": Self.invitation(organizer: "me@icloud.com"),
        ])
        let own = try await setup.call(
            "calendar_respond_to_invitation", ["eventId": "home/plain.ics", "response": "declined"])
        #expect(own.text.contains("This event has no attendees, so there is nothing to reply to."))
        let hosted = try await setup.call(
            "calendar_respond_to_invitation", ["eventId": "home/hosted.ics", "response": "declined"])
        #expect(hosted.text.contains("You organized this event, so there is nothing to reply to."))
        #expect(setup.home.writes.isEmpty)
    }

    // MARK: Delete

    @Test func deletesAWholeEventWithOneConditionalDelete() async throws {
        let setup = try Self.setup()
        let preview = try await setup.call("calendar_delete_event", ["eventId": "home/plain.ics"])
        #expect(preview.preview?["action"] == "delete")
        #expect(preview.preview?["version"] == "\"etag-1\"")
        #expect(setup.home.writes.isEmpty)

        let done = try await setup.call(
            "calendar_delete_event",
            ["eventId": "home/plain.ics", "confirmToken": preview.structured?["confirmToken"]])
        #expect(done.structured?["deleted"]?["scope"] == "event")
        let delete = try #require(setup.home.writes.first)
        #expect(setup.home.writes.count == 1)
        #expect(delete.method == "DELETE")
        #expect(delete.url.absoluteString == FakeCalendarHome.home + "home/plain.ics")
        #expect(delete.headers["If-Match"] == "\"etag-1\"")
        #expect(setup.home["home/plain.ics"] == nil)
        #expect(setup.home["home/weekly.ics"] != nil)
    }

    @Test func deletesOneOccurrenceByExcludingItFromTheSeries() async throws {
        let setup = try Self.setup()
        let listed = try await setup.call(
            "calendar_list_events", ["start": "2026-12-07", "end": "2026-12-08"])
        let occurrence = try #require(listed.events.first { $0["id"] == "home/weekly.ics" })
        let (preview, done) = try await setup.tester.confirm(
            "calendar_delete_event",
            ["eventId": "home/weekly.ics", "recurrenceId": occurrence["recurrenceId"]])
        #expect(preview.preview?["scope"] == "occurrence")
        #expect(done.structured?["deleted"]?["scope"] == "occurrence")
        let put = try #require(setup.home.writes.first)
        #expect(setup.home.writes.count == 1)
        #expect(put.method == "PUT")
        #expect(put.headers["If-Match"] == "\"etag-1\"")
        #expect(Self.body(put).contains("EXDATE"))
        #expect(setup.home["home/weekly.ics"] != nil)
    }

    // MARK: What is sent

    @Test func writesOnlyTouchOneResourceInTheCallersOwnCalendars() async throws {
        let setup = try Self.setup()
        _ = try await setup.tester.confirm("calendar_create_event", Self.lunch)
        _ = try await setup.tester.confirm("calendar_update_event", Self.rename)
        _ = try await setup.tester.confirm("calendar_delete_event", ["eventId": "home/weekly.ics"])
        #expect(setup.home.writes.count == 3)
        #expect(Set(setup.home.requests.map(\.method)).isSubset(of: ["PROPFIND", "REPORT", "PUT", "DELETE"]))
        for write in setup.home.writes {
            let path = write.url.absoluteString.dropFirst(FakeCalendarHome.home.count)
            #expect(write.url.absoluteString.hasPrefix(FakeCalendarHome.home))
            #expect(path.split(separator: "/").count == 2)
            #expect(write.headers["If-Match"] != nil || write.headers["If-None-Match"] == "*")
        }
    }

    @Test func reportsRejectedCredentialsWithoutLeakingThem() async throws {
        let setup = Setup(routes: [{ _ in DAVResponse(status: 401) }])
        let output = try await setup.call("calendar_create_event", Self.lunch)
        #expect(output.isError)
        #expect(output.text.contains("iCloud rejected the Apple ID or app-specific password"))
        #expect(setup.tester.authFailures == 1)
        #expect(!setup.seen(output).contains(Setup.password))
        #expect(!setup.tester.logHoldsCredentials)

        // Rejected at the commit, after a preview that worked.
        let late = Setup(try Self.events(), routes: [{ $0.method == "PUT" ? DAVResponse(status: 401) : nil }])
        let (_, done) = try await late.tester.confirm("calendar_update_event", Self.rename)
        #expect(done.isError)
        #expect(late.tester.authFailures == 1)
        #expect(late.tester.audits.first?["outcome"] == "failed")
        #expect(!late.seen(done).contains(Setup.password))
    }
}
