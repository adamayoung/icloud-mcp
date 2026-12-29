import CalendarTools
import DAVKit
import DAVTestSupport
import Foundation
import ICloudCalendar
import ICloudCore
import JSONKit
import MCPToolKit
import Synchronization
import TestSupport
import Testing
import ToolTestSupport

/// A feed transport that answers every request the same way and records what it was asked for.
final class FakeFeeds: FeedTransport {
    enum Answer: Sendable {
        case body(String)
        case status(Int)
        case failure(CalendarFeedError)
    }

    private let answer: Answer
    private let asked = Mutex<[URL]>([])

    init(_ answer: Answer = .status(404)) { self.answer = answer }

    var urls: [URL] { asked.withLock { $0 } }

    func get(_ url: URL, limits: FeedLimits) async throws(CalendarFeedError) -> FeedResponse {
        asked.withLock { $0.append(url) }
        switch answer {
        case .body(let body): return FeedResponse(status: 200, body: body)
        case .status(let status): return FeedResponse(status: status)
        case .failure(let error): throw error
        }
    }
}

/// The calendar tools on the real CalDAV code, against a fake iCloud.
struct Setup {
    static let password = ToolTester.appPassword

    let home: FakeCalendarHome
    let feeds: FakeFeeds
    let tester: ToolTester

    init(_ home: FakeCalendarHome, feeds: FakeFeeds = FakeFeeds()) {
        self.home = home
        self.feeds = feeds
        tester = ToolTester(
            CalendarTools(
                calendar: ICloudCalendarProvider(
                    transport: home.iCloud, feeds: feeds, productID: "-//icloud-mcp//test//EN",
                    // 3 December 2026, 12:00 UTC.
                    clock: { Date(timeIntervalSince1970: 1_796_299_200) }, newUID: { "NEW-UID-1" },
                    advice: .tools)))
    }

    init(_ events: [String: String] = [:], routes: [FakeICloud.Route] = []) {
        self.init(FakeCalendarHome(events, routes: routes))
    }

    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: RepoPaths.fixtures.appending(path: "ical/\(name).ics"), encoding: .utf8)
    }

    /// The events of `test/calendar/tools.test.ts`.
    static func usual() throws -> [String: String] {
        [
            "home/single.ics": try fixture("single-event"),
            "home/weekly.ics": try fixture("weekly-event"),
            "ABC-DEF/away.ics": try fixture("all-day-event"),
        ]
    }

    func call(_ name: String, _ arguments: JSONObject = [:]) async throws -> ToolOutput {
        try await tester.call(name, arguments)
    }

    /// Everything a caller or the log could see.
    func seen(_ outputs: ToolOutput...) -> String {
        (outputs.map(\.everything) + tester.logged).joined(separator: "\n")
    }
}

extension ToolOutput {
    var text: String {
        if case .text(let text) = content.first { text } else { "" }
    }

    var everything: String {
        content.map {
            switch $0 {
            case .text(let text): text
            case .image(let data, _): data.base64EncodedString()
            }
        }.joined(separator: "\n")
    }

    var events: [JSON] { structured?["events"]?.arrayValue ?? [] }
    var slots: [JSON] { structured?["slots"]?.arrayValue ?? [] }
}

@Suite struct CalendarToolListingTests {
    @Test(arguments: [
        "calendar_list_calendars", "calendar_list_events", "calendar_search_events",
        "calendar_find_free_slots", "calendar_get_event", "calendar_read_attachment",
    ])
    func isListedAsTheTypeScriptServerListsIt(name: String) throws {
        let tool = try #require(Setup().tester.registry.tools.first { $0.name == name })
        #expect(.object(tool.listing) == (try GoldenTools.listing(of: name)))
    }
}

@Suite struct CalendarReadToolTests {
    @Test func listsEventCalendarsOnly() async throws {
        let output = try await Setup().call("calendar_list_calendars")
        #expect(!output.isError)
        #expect(
            output.structured?["calendars"] == [
                [
                    "id": "home", "name": "Home", "description": "Family stuff", "color": "#34AADC",
                    "timeZone": "Europe/London", "readOnly": false, "subscribed": false,
                ],
                [
                    "id": "ABC-DEF", "name": "Shared & Work", "description": .null, "color": .null,
                    "timeZone": .null, "readOnly": true, "subscribed": false,
                ],
            ])
    }

    @Test func listsEventsAcrossCalendarsExpandedAndSorted() async throws {
        let setup = Setup(try Setup.usual())
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-11-30", "end": "2026-12-07", "timeZone": "Europe/London"])
        #expect(!output.isError)
        #expect(
            output.structured?["range"]
                == ["start": "2026-11-30T00:00:00.000Z", "end": "2026-12-07T00:00:00.000Z"])
        #expect(
            output.events.map {
                [$0["start"], $0["title"], $0["calendarName"], $0["id"], $0["recurrenceId"]]
            }
                == [
                    [
                        "2026-11-30T09:30:00+00:00", "Standup", "Home", "home/weekly.ics",
                        "2026-11-30T09:30:00Z",
                    ],
                    ["2026-12-03T14:00:00+00:00", "Design review", "Home", "home/single.ics", .null],
                    ["2026-12-05", "Weekend away", "Shared & Work", "ABC-DEF/away.ics", .null],
                ])
        #expect(output.structured?["count"] == 3)
        #expect(output.structured?["truncated"] == false)
        #expect(setup.home.reports.count == 2)
        // Widened by 26 hours each way, for all-day events in other zones.
        #expect(
            setup.home.reports.allSatisfy {
                FakeICloud.body($0).contains("start=\"20261128T220000Z\" end=\"20261208T020000Z\"")
            })
        #expect(Set(setup.home.requests.map(\.method)) == ["PROPFIND", "REPORT"])
    }

    @Test func filtersByCalendarAndAppliesTheLimit() async throws {
        let setup = Setup(try Setup.usual())
        let output = try await setup.call(
            "calendar_list_events",
            [
                "start": "2026-11-01T00:00:00Z", "end": "2026-12-31T00:00:00Z", "calendarIds": ["home"],
                "limit": 2,
            ])
        #expect(output.structured?["count"] == 2)
        #expect(output.structured?["truncated"] == true)
        #expect(output.events.count == 2)
        #expect(setup.home.reports.map(\.url.absoluteString) == [FakeCalendarHome.home + "home/"])
    }

    @Test func answersACalendarNameWithTheIDToUse() async throws {
        let output = try await Setup(try Setup.usual()).call(
            "calendar_list_events",
            ["start": "2026-12-01", "end": "2026-12-02", "calendarIds": ["home", "HOME ", "nope"]])
        #expect(output.isError)
        #expect(
            output.text
                == "Unknown calendar id(s): HOME , nope. calendarIds takes ids, not names: \"Home\" has the id "
                + "home. Use calendar_list_calendars to find the ids.")
    }

    @Test(
        arguments: [
            (["start": "tomorrow", "end": "2026-12-07"], "ISO 8601"),
            (["start": "2026-12-07", "end": "2026-12-01"], "end must be after start"),
            (["start": "2026-01-01", "end": "2027-06-01"], "at most 366 days"),
            (["start": "2026-12-01", "end": "2026-12-02", "calendarIds": ["nope"]], "Unknown calendar id"),
            (["start": "2026-12-01", "end": "2026-12-02", "timeZone": "Mars/Olympus"], "IANA time zone"),
            (["start": "2026-12-01", "end": "2026-12-02", "myEmails": ["not an email"]], "email"),
        ] as [(JSONObject, String)])
    func rejectsBadArguments(arguments: JSONObject, message: String) async throws {
        let output = try await Setup(try Setup.usual()).call("calendar_list_events", arguments)
        #expect(output.isError)
        #expect(output.text.contains(message))
    }

    @Test func getsOneEventInFullAndOneOccurrenceOfASeries() async throws {
        let setup = Setup(try Setup.usual())
        let single = try await setup.call("calendar_get_event", ["eventId": "home/single.ics"])
        let event = single.structured?["event"]
        #expect(event?["calendarId"] == "home")
        #expect(event?["calendarName"] == "Home")
        #expect(event?["title"] == "Design review")
        #expect(event?["description"] == "Bring the mocks.\nAnd coffee.")
        #expect(
            event?["attendees"]?.arrayValue?.map { $0["email"] } == ["alex@example.com", "sam@example.com"])
        #expect(event?["created"] == "2026-11-01T12:00:00Z")

        let moved = try await setup.call(
            "calendar_get_event",
            [
                "eventId": "home/weekly.ics", "recurrenceId": "2026-11-23T09:30:00Z",
                "timeZone": "America/New_York",
            ])
        #expect(moved.structured?["event"]?["title"] == "Standup (moved)")
        #expect(moved.structured?["event"]?["start"] == "2026-11-23T06:00:00-05:00")
    }

    @Test(arguments: ["../../other/x.ics", "home", "/abs.ics", "home/../x.ics", "home/a/b.ics"])
    func rejectsAnEventIDThatLeavesItsCalendarWithoutAskingICloudForIt(id: String) async throws {
        let setup = Setup(try Setup.usual())
        let output = try await setup.call("calendar_get_event", ["eventId": .string(id)])
        #expect(output.isError)
        #expect(setup.home.reports.isEmpty)
    }

    @Test func reportsMissingEvents() async throws {
        let setup = Setup(try Setup.usual())
        let missing = try await setup.call("calendar_get_event", ["eventId": "home/missing.ics"])
        #expect(missing.isError)
        #expect(missing.text.contains("No event with id home/missing.ics"))
        let occurrence = try await setup.call(
            "calendar_get_event", ["eventId": "home/single.ics", "recurrenceId": "2031-01-01T00:00:00Z"])
        #expect(occurrence.text == "Event home/single.ics has no occurrence 2031-01-01T00:00:00Z")
    }

    @Test func searchesByTitleAttendeeAndLocationAcrossCalendars() async throws {
        let setup = Setup(try Setup.usual())
        func search(_ query: String) async throws -> ToolOutput {
            let output = try await setup.call(
                "calendar_search_events",
                [
                    "query": .string(query), "start": "2026-11-01", "end": "2026-12-31",
                    "timeZone": "Europe/London",
                ])
            #expect(!output.isError)
            return output
        }
        let byAttendee = try await search("ALEX@example")
        #expect(byAttendee.structured?["query"] == "ALEX@example")
        #expect(byAttendee.events.map { $0["id"] } == ["home/single.ics"])
        for query in ["room 4", "jo bloggs", "design", "DÉSIGN"] {
            #expect(try await search(query).events.map { $0["title"] } == ["Design review"])
        }
        // Only the moved occurrence of the weekly series has "(moved)" in its title.
        #expect(try await search("moved").events.map { $0["recurrenceId"] } == ["2026-11-23T09:30:00Z"])
        // Nov 2, 9, 23 (moved), 30 and Dec 7, 14, 21, 28; 16 Nov is cancelled.
        #expect(try await search("standup").structured?["count"] == 8)
        #expect(try await search("nothing like this").events.isEmpty)
    }

    @Test(
        arguments: [
            ["query": "", "start": "2026-12-01", "end": "2026-12-02"],
            ["query": "   ", "start": "2026-12-01", "end": "2026-12-02"],
            ["query": "x", "start": "2026-12-02", "end": "2026-12-01"],
            ["query": "x", "start": "2026-12-01", "end": "2026-12-02", "calendarIds": ["nope"]],
        ] as [JSONObject])
    func rejectsBadSearchArguments(arguments: JSONObject) async throws {
        #expect(try await Setup(try Setup.usual()).call("calendar_search_events", arguments).isError)
    }

    @Test(arguments: ["calendar_list_calendars", "calendar_search_events", "calendar_find_free_slots"])
    func reportsRejectedCredentialsWithoutLeakingThem(tool: String) async throws {
        let setup = Setup(routes: [{ _ in DAVResponse(status: 401) }])
        let output = try await setup.call(
            tool,
            tool == "calendar_list_calendars"
                ? [:]
                : [
                    "query": "x", "start": "2026-12-01", "end": "2026-12-02", "durationMinutes": 30,
                    "timeZone": "Europe/London",
                ])
        #expect(output.isError)
        #expect(output.text.contains("rejected the Apple ID or app-specific password"))
        #expect(setup.tester.authFailures == 1)
        #expect(!setup.seen(output).contains(Setup.password))
        #expect(!setup.seen(output).contains(ToolTester.appleID))
    }

    @Test func saysWhatICloudAnsweredInItsOwnWords() async throws {
        let failing = Setup(routes: [{ _ in DAVResponse(status: 503) }])
        #expect(try await failing.call("calendar_list_calendars").text == "iCloud Calendar returned HTTP 503")
        #expect(!failing.tester.logHoldsCredentials)
    }
}

@Suite struct CalendarFreeTimeToolTests {
    static func events() throws -> [String: String] {
        try Setup.usual().merging([
            "ABC-DEF/cancelled.ics": try Setup.fixture("cancelled-event"),
            "ABC-DEF/dayoff.ics": try Setup.fixture("busy-all-day-event"),
        ]) { $1 }
    }

    @Test func findsFreeTimeInsideWorkingHours() async throws {
        let output = try await Setup(try Self.events()).call(
            "calendar_find_free_slots",
            ["start": "2026-11-30", "end": "2026-12-05", "durationMinutes": 30, "timeZone": "Europe/London"])
        #expect(!output.isError)
        let content = output.structured
        #expect(
            content?["range"] == ["start": "2026-11-30T00:00:00+00:00", "end": "2026-12-05T00:00:00+00:00"])
        #expect(
            content?["workingHours"]
                == ["start": "09:00", "end": "17:00", "days": ["mon", "tue", "wed", "thu", "fri"]])
        #expect(content?["busyEvents"] == 3)
        // The busy all-day day off (Wednesday) blocks the day; the free all-day event doesn't.
        #expect(
            output.slots.map { [$0["start"], $0["end"], $0["minutes"]] } == [
                ["2026-11-30T09:00:00+00:00", "2026-11-30T09:30:00+00:00", 30],
                ["2026-11-30T10:00:00+00:00", "2026-11-30T17:00:00+00:00", 420],
                ["2026-12-01T09:00:00+00:00", "2026-12-01T17:00:00+00:00", 480],
                ["2026-12-03T09:00:00+00:00", "2026-12-03T14:00:00+00:00", 300],
                ["2026-12-03T15:00:00+00:00", "2026-12-03T17:00:00+00:00", 120],
                ["2026-12-04T09:00:00+00:00", "2026-12-04T17:00:00+00:00", 480],
            ])
        #expect(content?["count"] == 6)
    }

    @Test func ignoresAllDayEventsWhenAsked() async throws {
        let output = try await Setup(try Self.events()).call(
            "calendar_find_free_slots",
            [
                "start": "2026-12-02", "end": "2026-12-03", "durationMinutes": 30,
                "timeZone": "Europe/London",
                "includeAllDayEvents": false,
            ])
        #expect(output.structured?["busyEvents"] == 0)
        #expect(
            output.structured?["slots"] == [
                ["start": "2026-12-02T09:00:00+00:00", "end": "2026-12-02T17:00:00+00:00", "minutes": 480]
            ])
    }

    @Test func honoursCustomHoursDaysAndDuration() async throws {
        let setup = Setup(try Self.events())
        func slots(_ minutes: Int) async throws -> JSON? {
            try await setup.call(
                "calendar_find_free_slots",
                [
                    "start": "2026-11-30", "end": "2026-12-05", "durationMinutes": .int(minutes),
                    "timeZone": "America/New_York", "workdayStart": "08:00", "workdayEnd": "10:30",
                    "workingDays": ["wed", "thu"],
                ]
            ).structured?["slots"]
        }
        // Wednesday is the busy day off; Thursday has the 09:00 New York design review.
        #expect(try await slots(90) == [])
        #expect(
            try await slots(60) == [
                ["start": "2026-12-03T08:00:00-05:00", "end": "2026-12-03T09:00:00-05:00", "minutes": 60]
            ])
    }

    @Test(
        arguments: [
            (["timeZone": "Mars/Olympus"], "Input validation error"),
            (["durationMinutes": 0], "Input validation error"),
            (["durationMinutes": 1441], "Input validation error"),
            (["workdayStart": "9am"], "Must be HH:MM"),
            (["workdayStart": "17:00", "workdayEnd": "09:00"], "workdayEnd must be after workdayStart"),
            (["workingDays": []], "Input validation error"),
            (["workingDays": ["funday"]], "Input validation error"),
            (["limit": 501], "Input validation error"),
            (["end": "2027-12-31"], "at most 366 days"),
            (["calendarIds": ["nope"]], "Unknown calendar id"),
        ] as [(JSONObject, String)])
    func rejectsBadArguments(overrides: JSONObject, message: String) async throws {
        let arguments: JSONObject = [
            "start": "2026-12-01", "end": "2026-12-02", "durationMinutes": 30, "timeZone": "Europe/London",
        ]
        let output = try await Setup(try Setup.usual()).call(
            "calendar_find_free_slots", arguments.merging(overrides))
        #expect(output.isError)
        #expect(output.text.contains(message))
    }
}

@Suite struct CalendarInvitationToolTests {
    static func invitation(_ uid: String, _ start: String, _ end: String, _ reply: String) -> String {
        [
            "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:\(uid)", "DTSTAMP:20261101T000000Z",
            "DTSTART:\(start)", "DTEND:\(end)", "SUMMARY:\(uid)", "ORGANIZER:mailto:boss@example.com",
            "ATTENDEE;PARTSTAT=\(reply):mailto:Owner@Example.com",
            "ATTENDEE;PARTSTAT=ACCEPTED:mailto:pal@example.com", "END:VEVENT", "END:VCALENDAR",
        ].joined(separator: "\r\n")
    }

    static let invitations = [
        "home/maybe.ics": invitation("Maybe", "20261130T110000Z", "20261130T120000Z", "TENTATIVE"),
        "home/nope.ics": invitation("Nope", "20261130T130000Z", "20261130T140000Z", "DECLINED"),
        "home/later.ics": invitation("Later", "20261130T150000Z", "20261130T153000Z", "NEEDS-ACTION"),
    ]

    static func setup(_ events: [String: String], owner: String = "owner@example.com") -> Setup {
        Setup(
            FakeCalendarHome(
                events, owner: FakeCalendarHome.ownerAnswer(addresses: [("mailto:\(owner)", false)])))
    }

    static func asksWhoTheOwnerIs(_ setup: Setup) -> Bool {
        setup.home.requests.contains { FakeICloud.body($0).contains("calendar-user-address-set") }
    }

    @Test func showsTheOwnersReplyOnEachInvitationAndNullOnOtherEvents() async throws {
        let setup = Self.setup(
            Self.invitations.merging(["ABC-DEF/away.ics": try Setup.fixture("all-day-event")]) { $1 })
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-11-30", "end": "2026-12-07"])
        #expect(!output.isError)
        #expect(
            output.events.map { [$0["title"], $0["myResponse"]] } == [
                ["Maybe", "tentative"], ["Nope", "declined"], ["Later", "needs-action"],
                ["Weekend away", .null],
            ])
        #expect(!setup.seen(output).contains(Setup.password))
    }

    @Test func matchesExtraAddressesTheCallerNames() async throws {
        let setup = Self.setup(Self.invitations, owner: "someone-else@example.com")
        let arguments: JSONObject = ["query": "maybe", "start": "2026-11-30", "end": "2026-12-01"]
        let without = try await setup.call("calendar_search_events", arguments)
        #expect(without.events.first?["myResponse"] == .null)
        let with = try await setup.call(
            "calendar_search_events", arguments.merging(["myEmails": ["owner@example.com"]]))
        #expect(with.events.first?["myResponse"] == "tentative")
    }

    @Test func skipsTheOwnerLookupWhenNoEventIsAnInvitation() async throws {
        let setup = Self.setup(["ABC-DEF/away.ics": try Setup.fixture("all-day-event")])
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-11-30", "end": "2026-12-07"])
        #expect(!output.isError)
        #expect(!Self.asksWhoTheOwnerIs(setup))
    }

    @Test func showsTheReplyOnASingleEvent() async throws {
        let output = try await Self.setup(Self.invitations).call(
            "calendar_get_event", ["eventId": "home/maybe.ics"])
        #expect(output.structured?["event"]?["myResponse"] == "tentative")
    }

    @Test func declinedNeverBlocksAndMaybesAreSoftUnlessAsked() async throws {
        let setup = Self.setup(Self.invitations)
        let arguments: JSONObject = [
            "start": "2026-11-30", "end": "2026-12-01", "durationMinutes": 30, "timeZone": "Europe/London",
        ]
        let soft = try await setup.call("calendar_find_free_slots", arguments)
        #expect(!soft.isError)
        #expect(soft.structured?["busyEvents"] == 1)
        #expect(soft.structured?["declinedEvents"] == 1)
        #expect(soft.structured?["tentativeEvents"] == 1)
        #expect(
            soft.structured?["slots"] == [
                [
                    "start": "2026-11-30T09:00:00+00:00", "end": "2026-11-30T15:00:00+00:00", "minutes": 360,
                    "tentativeOverlaps": [
                        [
                            "id": "home/maybe.ics", "recurrenceId": .null, "title": "Maybe",
                            "calendarName": "Home", "start": "2026-11-30T11:00:00+00:00",
                            "end": "2026-11-30T12:00:00+00:00",
                        ]
                    ],
                ],
                ["start": "2026-11-30T15:30:00+00:00", "end": "2026-11-30T17:00:00+00:00", "minutes": 90],
            ])

        let hard = try await setup.call(
            "calendar_find_free_slots", arguments.merging(["tentativeIsBusy": true]))
        #expect(hard.structured?["busyEvents"] == 2)
        #expect(hard.structured?["tentativeEvents"] == 0)
        #expect(
            hard.slots.map { [$0["start"], $0["end"], $0["minutes"]] } == [
                ["2026-11-30T09:00:00+00:00", "2026-11-30T11:00:00+00:00", 120],
                ["2026-11-30T12:00:00+00:00", "2026-11-30T15:00:00+00:00", 180],
                ["2026-11-30T15:30:00+00:00", "2026-11-30T17:00:00+00:00", 90],
            ])
    }
}

@Suite struct SubscribedCalendarToolTests {
    static let standupID = "sub-1234/" + EventReader.feedResourceName(uid: "standup@google.com")

    static func setup(_ answer: FakeFeeds.Answer, feed: String? = FakeCalendarHome.feedAddress) throws
        -> Setup
    {
        Setup(
            FakeCalendarHome(
                ["home/single.ics": try Setup.fixture("single-event")], subscription: .listed(feed: feed)),
            feeds: FakeFeeds(answer))
    }

    static func servesFeed() throws -> Setup {
        try setup(.body(try Setup.fixture("google-feed")))
    }

    @Test func listsASubscribedCalendarBesideTheOthers() async throws {
        let output = try await Self.servesFeed().call("calendar_list_calendars")
        #expect(
            output.structured?["calendars"]?.arrayValue?.last == [
                "id": "sub-1234", "name": "Google Work", "description": .null, "color": "#FF2968",
                "timeZone": .null, "readOnly": true, "subscribed": true,
            ])
        #expect(!output.everything.contains("s3cr3t"))
    }

    @Test func listsFeedEventsExpandedWithoutTheFeedAddress() async throws {
        let setup = try Self.servesFeed()
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-11-30", "end": "2026-12-04", "timeZone": "Europe/London"])
        #expect(!output.isError)
        let work = output.events.filter { $0["calendarId"] == "sub-1234" }
        #expect(
            work.map { [$0["title"], $0["start"]] } == [
                ["Stand-up", "2026-11-30T09:30:00+00:00"],
                ["Stand-up (moved)", "2026-12-02T11:00:00+00:00"],
                ["Sprint planning", "2026-12-03T14:00:00+00:00"],
            ])
        #expect(work.first?["id"] == .string(Self.standupID))
        #expect(work.first?["calendarName"] == "Google Work")
        #expect(output.events.contains { $0["calendarId"] == "home" })
        #expect(output.structured?["unavailableCalendars"] == nil)

        // Fetched once, over https, by the feed transport: never through the credentialed client.
        #expect(
            setup.feeds.urls.map(\.absoluteString)
                == ["https://calendar.example.com/ical/work%40example.com/private-s3cr3t/basic.ics"])
        #expect(setup.home.requests.allSatisfy { $0.url.host()?.hasSuffix("icloud.com") == true })
        #expect(!setup.home.requests.contains { $0.url.absoluteString.contains("sub-1234") })
        #expect(!setup.seen(output).contains("s3cr3t"))
    }

    @Test func getsAFeedEventAndOneOccurrenceOfIt() async throws {
        let setup = try Self.servesFeed()
        let series = try await setup.call("calendar_get_event", ["eventId": .string(Self.standupID)])
        #expect(!series.isError)
        #expect(series.structured?["event"]?["title"] == "Stand-up")
        #expect(series.structured?["event"]?["recurrenceRule"] == "FREQ=WEEKLY;BYDAY=MO,WE")

        let listed = try await setup.call(
            "calendar_list_events", ["start": "2026-12-02", "end": "2026-12-03"])
        let moved = try #require(listed.events.first { $0["title"] == "Stand-up (moved)" })
        let occurrence = try await setup.call(
            "calendar_get_event", ["eventId": .string(Self.standupID), "recurrenceId": moved["recurrenceId"]])
        #expect(occurrence.structured?["event"]?["title"] == "Stand-up (moved)")

        let missing = try await setup.call(
            "calendar_get_event",
            ["eventId": .string("sub-1234/" + EventReader.feedResourceName(uid: "nope"))])
        #expect(missing.isError)
        #expect(missing.text.contains("No event with id"))
        #expect(!setup.seen(series, occurrence, missing).contains("s3cr3t"))
    }

    @Test func skipsAFailingFeedButStillListsTheOtherCalendarsAndSaysSo() async throws {
        let setup = try Self.setup(.status(404))
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-12-01", "end": "2026-12-05"])
        #expect(!output.isError)
        #expect(!output.events.isEmpty)
        #expect(
            output.structured?["unavailableCalendars"] == [
                [
                    "calendarId": "sub-1234", "name": "Google Work",
                    "reason": "The subscribed calendar’s feed returned HTTP 404",
                ]
            ])
        let event = try await setup.call("calendar_get_event", ["eventId": .string(Self.standupID)])
        #expect(event.isError)
        #expect(event.text.contains("HTTP 404"))
        #expect(!setup.seen(output, event).contains("s3cr3t"))
        #expect(!setup.seen(output, event).contains(Setup.password))
    }

    @Test func reportsAFeedThatIsNotReadableAsUnavailable() async throws {
        let setup = try Self.setup(.body("BEGIN:VCALENDAR\r\nnot a calendar line\r\nEND:VCALENDAR"))
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-12-01", "end": "2026-12-05"])
        #expect(!output.events.isEmpty)
        #expect(
            output.structured?["unavailableCalendars"]?[0]?["reason"]?.stringValue?.contains("readable")
                == true)
    }

    @Test func reportsASubscriptionWithNoFeedAddressAsUnavailable() async throws {
        let setup = try Self.setup(.body(try Setup.fixture("google-feed")), feed: nil)
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-12-01", "end": "2026-12-05"])
        #expect(
            output.structured?["unavailableCalendars"]?[0]?["reason"]?.stringValue?.contains("address")
                == true)
        #expect(setup.feeds.urls.isEmpty)
    }

    @Test func fetchesNoFeedWhenICloudRejectsTheCredentials() async throws {
        let setup = Setup(
            FakeCalendarHome(
                subscription: .listed(feed: FakeCalendarHome.feedAddress),
                routes: [{ _ in DAVResponse(status: 401) }]),
            feeds: FakeFeeds(.body("")))
        let output = try await setup.call(
            "calendar_list_events", ["start": "2026-12-01", "end": "2026-12-05"])
        #expect(output.isError)
        #expect(setup.tester.authFailures == 1)
        #expect(setup.feeds.urls.isEmpty)
    }
}

@Suite struct CalendarAttachmentToolTests {
    static let managed = "https://p42-caldav.icloud.com/123456/calendars/attachments/AbC123/notes.txt"
    static let content = "https://cvws.icloud-content.com/B/signed/notes.txt"
    static let eventID = "home/planning.ics"
    static let feedEventID = "sub-1234/" + EventReader.feedResourceName(uid: "feed-1@example.com")
    static let notes = Data("Agenda item one".utf8)

    static func png() throws -> Data {
        try Data(contentsOf: RepoPaths.fixtures.appending(path: "attachment/dot.png"))
    }

    static func event(uid: String, _ lines: [String]) -> String {
        ([
            "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Apple Inc.//iCloud//EN", "BEGIN:VEVENT",
            "UID:\(uid)",
            "DTSTAMP:20261101T120000Z", "DTSTART:20261210T100000Z", "DTEND:20261210T110000Z",
            "SUMMARY:Planning",
        ] + lines + ["END:VEVENT", "END:VCALENDAR"]).joined(separator: "\r\n")
    }

    static func planning() throws -> String {
        event(
            uid: "attach-1",
            [
                "ATTACH;VALUE=BINARY;ENCODING=BASE64;FMTTYPE=image/png;X-APPLE-FILENAME=dot.png:"
                    + (try png()).base64EncodedString(),
                "ATTACH;MANAGED-ID=AbC123;FILENAME=notes.txt;FMTTYPE=text/plain;SIZE=\(notes.count):\(managed)",
                "ATTACH;FMTTYPE=application/vnd.google-apps.document:https://docs.example.com/d/xyz",
                // Claims to be stored in iCloud but points elsewhere: a link, never fetched.
                "ATTACH;MANAGED-ID=evil;FILENAME=x.pdf:https://attacker.example.com/x.pdf",
            ])
    }

    static let feed = event(
        uid: "feed-1@example.com",
        [
            "ATTACH;MANAGED-ID=x;FILENAME=notes.txt:\(managed)",
            "ATTACH;VALUE=BINARY;ENCODING=BASE64;FMTTYPE=text/plain:"
                + Data("hello".utf8).base64EncodedString(),
        ])

    static let servesNotes: FakeICloud.Route = { request in
        request.method == "GET" && request.url.absoluteString == managed
            ? DAVResponse(status: 200, headers: ["content-type": "text/plain"], body: notes) : nil
    }

    static func setup(_ download: @escaping FakeICloud.Route = servesNotes) throws -> Setup {
        Setup(
            FakeCalendarHome(
                [eventID: try planning()], subscription: .listed(feed: FakeCalendarHome.feedAddress),
                routes: [download]),
            feeds: FakeFeeds(.body(feed)))
    }

    static func info(_ output: ToolOutput) throws -> JSON { try JSON(parsing: output.text) }

    static func second(_ output: ToolOutput) -> String? {
        if output.content.count > 1, case .text(let text) = output.content[1] { text } else { nil }
    }

    @Test func listsAttachmentsWithoutTheirDataOrICloudAddress() async throws {
        let output = try await Self.setup().call("calendar_get_event", ["eventId": .string(Self.eventID)])
        let listed = output.structured?["event"]?["attachments"]?.arrayValue ?? []
        #expect(listed.map { $0["source"] } == ["inline", "icloud", "link", "link"])
        #expect(listed.last?["url"] == "https://attacker.example.com/x.pdf")
        #expect(listed[1]["url"] == .null)
        #expect(!output.everything.contains(try Self.png().base64EncodedString()))
        #expect(!output.everything.contains("AbC123"))
    }

    @Test func showsAnInlineImageWithoutAnyExtraRequest() async throws {
        let setup = try Self.setup()
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 1])
        #expect(!output.isError)
        #expect(
            try Self.info(output) == [
                "eventId": .string(Self.eventID), "index": 1, "source": "inline", "filename": "dot.png",
                "mimeType": "image/png", "size": .int(try Self.png().count), "format": "image",
            ])
        #expect(output.content.last == .image(try Self.png(), mimeType: "image/png"))
        #expect(!setup.home.requests.contains { $0.method == "GET" })
    }

    @Test func downloadsAFileStoredInICloudWithGETAndTheCallersCredentials() async throws {
        let setup = try Self.setup()
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 2])
        #expect(!output.isError)
        #expect(try Self.info(output)["source"] == "icloud")
        #expect(Self.second(output) == "Agenda item one")
        let get = try #require(setup.home.requests.first { $0.method == "GET" })
        #expect(get.url.absoluteString == Self.managed)
        #expect(get.headers["Authorization"] == FakeICloud.authorization)
        #expect(setup.home.requests.allSatisfy { ["PROPFIND", "REPORT", "GET"].contains($0.method) })
    }

    @Test func followsARedirectToApplesContentHostWithoutCredentials() async throws {
        let setup = try Self.setup { request in
            guard request.method == "GET" else { return nil }
            if request.url.absoluteString == Self.managed {
                return DAVResponse(status: 302, headers: ["location": Self.content])
            }
            return request.url.absoluteString == Self.content
                ? DAVResponse(status: 200, body: Self.notes) : nil
        }
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 2])
        #expect(!output.isError)
        #expect(Self.second(output) == "Agenda item one")
        let hop = try #require(setup.home.requests.first { $0.url.absoluteString == Self.content })
        #expect(hop.headers["Authorization"] == nil)
    }

    @Test func refusesARedirectAnywhereElse() async throws {
        let setup = try Self.setup { request in
            request.method == "GET"
                ? DAVResponse(status: 302, headers: ["location": "https://attacker.example.com/steal"]) : nil
        }
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 2])
        #expect(output.isError)
        #expect(!setup.home.requests.contains { $0.url.absoluteString.contains("attacker") })
    }

    @Test func neverFetchesLinksEvenOnesThatClaimToBeStoredInICloud() async throws {
        let setup = try Self.setup()
        for index in [3, 4] {
            let output = try await setup.call(
                "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": .int(index)])
            #expect(output.isError)
            #expect(output.text.contains("is a link, which is not downloaded"))
        }
        #expect(!setup.home.requests.contains { $0.method == "GET" })
    }

    @Test func refusesAFileBiggerThanTheLimit() async throws {
        let setup = try Self.setup { request in
            request.method == "GET"
                ? DAVResponse(
                    status: 200, headers: ["content-length": String(50 * 1024 * 1024)], body: Self.notes)
                : nil
        }
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 2])
        #expect(output.isError)
        #expect(output.text.contains("over the 10.0 MB limit"))
    }

    @Test func readsInlineAttachmentsOfSubscribedEventsButNeverSendsThemCredentials() async throws {
        let setup = try Self.setup()
        let inline = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.feedEventID), "index": 2])
        #expect(!inline.isError)
        #expect(Self.second(inline) == "hello")
        let stored = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.feedEventID), "index": 1])
        #expect(stored.isError)
        #expect(!setup.home.requests.contains { $0.method == "GET" })
    }

    @Test func explainsAMissingAttachmentIndexOrEvent() async throws {
        let setup = try Self.setup()
        let missing = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 9])
        #expect(missing.text.contains("has 4 attachment(s); there is no index 9"))
        #expect(
            try await setup.call("calendar_read_attachment", ["eventId": "home/nope.ics", "index": 1]).isError
        )
        #expect(try await setup.call("calendar_read_attachment", ["eventId": "../x", "index": 1]).isError)
    }

    @Test func reportsRejectedCredentialsWithoutLeakingThem() async throws {
        let setup = try Self.setup { $0.method == "GET" ? DAVResponse(status: 401) : nil }
        let output = try await setup.call(
            "calendar_read_attachment", ["eventId": .string(Self.eventID), "index": 2])
        #expect(output.isError)
        #expect(setup.tester.authFailures == 1)
        #expect(!setup.seen(output).contains(Setup.password))
    }
}
