import Foundation
import ICloudCalendar
import ICloudCore
import ICloudMail
import JSONKit
import MCPToolKit
import Testing
import ToolTestSupport

@testable import AccountTools

private let issued = 1_790_812_800_000  // 2026-10-01T00:00:00Z
private let now = Date(timeIntervalSince1970: 1_798_000_000)

private func tester(
    mail: FakeMail = FakeMail(), calendar: FakeCalendar = FakeCalendar(),
    contacts: FakeContacts = FakeContacts()
) -> ToolTester {
    ToolTester(AccountTools(mail: mail, calendar: calendar, contacts: contacts, now: { now }))
}

private func collection(_ id: String, token: String?, components: [String] = ["VEVENT"]) -> CalendarCollection
{
    CalendarCollection(
        id: id, displayName: "Name of \(id)", components: components, readOnly: false, syncToken: token)
}

private func event(_ id: String, created: Date?) -> EventRecord {
    let time = EventTime(
        start: "2026-12-03T14:00:00+00:00", end: "2026-12-03T14:45:00+00:00", allDay: false,
        timeZone: "Europe/London")
    let summary = EventSummary(
        id: EventID(rawValue: id), calendarID: "home", uid: "u", recurring: false, title: "Design review",
        time: time)
    return EventRecord(
        event: EventDetail(
            summary: summary, created: created,
            lastModified: created == nil ? nil : Date(timeIntervalSince1970: 0)))
}

private func text(_ output: ToolOutput) -> String {
    output.content.map { if case .text(let text) = $0 { text } else { "" } }.joined()
}

private func nextCursor(_ output: ToolOutput) throws -> ChangeCursor {
    try ChangeCursor(decoding: try #require(output.structured?["cursor"]?.stringValue))
}

@Suite struct AccountToolsTests {
    @Test func listsWhatTheTypeScriptServerLists() throws {
        let tools = AccountTools(mail: FakeMail(), calendar: FakeCalendar(), contacts: FakeContacts()).tools
        #expect(
            tools.map(\.name) == [
                "account_list_changes", "account_get_identity", "account_diagnose_mail",
                "account_diagnose_dav",
            ])
        for tool in tools {
            #expect(JSON.object(tool.listing) == (try GoldenTools.listing(of: tool.name)), "\(tool.name)")
        }
    }

    // MARK: Changes feed

    @Test func theFirstCallSetsABaselineWithoutReadingAnything() async throws {
        let mail = FakeMail()
        let calendar = FakeCalendar([
            collection("home", token: "h1"), collection("feed", token: nil),
            collection("tasks", token: "t1", components: ["VTODO"]),
        ])
        let output = try await tester(mail: mail, calendar: calendar).call("account_list_changes")

        let empty: JSONObject = ["changedCount": 0, "removedCount": 0, "changed": [], "removed": []]
        func untouched(_ id: String, _ state: String) -> JSON {
            let start: JSONObject = [
                "calendarId": .string(id), "name": .string("Name of \(id)"), "state": .string(state),
                "truncated": false,
            ]
            return .object(start.merging(empty))
        }
        var result = try #require(output.structured)
        result["cursor"] = nil
        #expect(
            JSON.object(result) == [
                "since": .null, "baseline": true,
                "mail": [
                    "newCount": 0,
                    "folders": [
                        [
                            "folder": "INBOX", "state": "baseline", "newCount": 0, "messages": [],
                            "truncated": false,
                        ]
                    ],
                ],
                "calendar": [
                    "changedCount": 0, "removedCount": 0,
                    "calendars": [untouched("home", "baseline"), untouched("feed", "untracked")],
                    "removedCalendars": [],
                ],
            ])
        #expect(
            try nextCursor(output)
                == ChangeCursor(
                    issued: 1_798_000_000_000, mail: ["INBOX": .init(v: "77", n: 3)],
                    calendars: ["home": "h1"]))
        #expect(mail.calls == ["connect", "status INBOX"])
        #expect(calendar.calls == ["list"])
    }

    @Test func reportsWhatChangedSinceTheCursor() async throws {
        let message = NewMailMessage(
            uid: 6, subject: "Hello", from: [MailAddress(address: "sam@example.com")],
            date: Date(timeIntervalSince1970: 0), seen: false, hasAttachments: true, mailingList: true)
        let mail = FakeMail(
            states: [MailboxState(path: "INBOX", uidValidity: 77, uidNext: 7)],
            page: NewMailPage(total: 2, messages: [message]))
        let before = Date(timeIntervalSince1970: Double(issued) / 1000 - 1)
        let since = Date(timeIntervalSince1970: Double(issued) / 1000)
        let calendar = FakeCalendar(
            [collection("home", token: "h2"), collection("work", token: "w1")],
            changes: [
                "home": .changes(
                    token: "h3",
                    changed: [
                        event("home/new.ics", created: since), event("home/old.ics", created: before),
                        event("home/unknown.ics", created: nil),
                    ],
                    changedCount: 3,
                    removed: (1...4).map { EventID(rawValue: "home/gone\($0).ics") })
            ])
        let cursor = ChangeCursor(
            issued: issued, mail: ["INBOX": .init(v: "77", n: 5)],
            calendars: ["home": "h1", "work": "w1", "gone": "x"])

        let output = try await tester(mail: mail, calendar: calendar).call(
            "account_list_changes",
            ["cursor": .string(try cursor.encoded()), "limit": 3, "timeZone": "europe/london"])
        let result = try #require(output.structured)

        #expect(result["since"] == "2026-10-01T00:00:00.000Z")
        #expect(result["baseline"] == false)
        #expect(
            result["mail"] == [
                "newCount": 2,
                "folders": [
                    [
                        "folder": "INBOX", "state": "ok", "newCount": 2, "truncated": true,
                        "messages": [
                            [
                                "uid": 6, "subject": "Hello",
                                "from": [["name": .null, "address": "sam@example.com"]],
                                "date": "1970-01-01T00:00:00.000Z", "seen": false, "hasAttachments": true,
                                "mailingList": true,
                            ]
                        ],
                    ]
                ],
            ])
        let events = try #require(result["calendar"])
        #expect(events["changedCount"] == 3)
        #expect(events["removedCount"] == 4)
        #expect(events["removedCalendars"] == ["gone"])
        let home = try #require(events["calendars"]?[0])
        #expect(
            home["changed"]?[0] == [
                "id": "home/new.ics", "change": "added", "title": "Design review",
                "start": "2026-12-03T14:00:00+00:00", "end": "2026-12-03T14:45:00+00:00", "allDay": false,
                "recurring": false, "lastModified": "1970-01-01T00:00:00Z",
            ])
        #expect(home["changed"]?[1]?["change"] == "updated")
        #expect(home["changed"]?[2]?["change"] == "updated")
        #expect(home["removed"] == ["home/gone1.ics", "home/gone2.ics", "home/gone3.ics"])
        #expect(home["truncated"] == true)
        #expect(events["calendars"]?[1]?["state"] == "ok")

        // Only the calendar whose token moved is asked, and only the new UIDs are.
        #expect(calendar.calls == ["list", "changes home h1 3 Europe/London"])
        #expect(mail.calls == ["connect", "status INBOX", "new INBOX 5..<7 3"])
        let next = try nextCursor(output)
        #expect(next.mail == ["INBOX": .init(v: "77", n: 7)])
        #expect(next.calendars == ["home": "h3", "work": "w1"])
    }

    @Test func resetsWhatICloudCanNoLongerCompare() async throws {
        let calendar = FakeCalendar([collection("home", token: "h9")], changes: ["home": .expired])
        let cursor = ChangeCursor(
            issued: 1, mail: ["INBOX": .init(v: "1", n: 50)], calendars: ["home": "h1"])
        let output = try await tester(calendar: calendar).call(
            "account_list_changes", ["cursor": .string(try cursor.encoded())])
        #expect(output.structured?["mail"]?["folders"]?[0]?["state"] == "reset")
        #expect(output.structured?["calendar"]?["calendars"]?[0]?["state"] == "reset")
        let next = try nextCursor(output)
        #expect(next.mail == ["INBOX": .init(v: "77", n: 3)])
        #expect(next.calendars == ["home": "h9"])
    }

    @Test func doesNotOpenAFolderWithNothingNew() async throws {
        let mail = FakeMail()
        for uidNext in [3, 9, 5_000_000_000] {
            let cursor = ChangeCursor(issued: 1, mail: ["INBOX": .init(v: "77", n: uidNext)])
            let output = try await tester(mail: mail).call(
                "account_list_changes", ["cursor": .string(try cursor.encoded()), "calendar": false])
            #expect(output.structured?["mail"]?["folders"]?[0]?["state"] == "ok")
        }
        #expect(!mail.calls.contains { $0.hasPrefix("new") })
    }

    @Test func aSectionSwitchedOffKeepsItsState() async throws {
        let mail = FakeMail()
        let calendar = FakeCalendar([collection("home", token: "h1")])
        let cursor = ChangeCursor(
            issued: 1, mail: ["INBOX": .init(v: "1", n: 9)], calendars: ["home": "h0"])
        let encoded = JSON.string(try cursor.encoded())

        let withoutMail = try await tester(mail: mail, calendar: FakeCalendar()).call(
            "account_list_changes", ["cursor": encoded, "mail": false])
        #expect(withoutMail.structured?["mail"] == nil)
        #expect(mail.calls.isEmpty)
        #expect(try nextCursor(withoutMail).mail == cursor.mail)

        let withoutCalendar = try await tester(mail: mail, calendar: calendar).call(
            "account_list_changes", ["cursor": encoded, "calendar": false])
        #expect(withoutCalendar.structured?["calendar"] == nil)
        #expect(calendar.calls.isEmpty)
        #expect(try nextCursor(withoutCalendar).calendars == cursor.calendars)
    }

    @Test func readsAFolderAskedForTwiceOnce() async throws {
        let mail = FakeMail()
        let output = try await tester(mail: mail).call(
            "account_list_changes", ["folders": ["INBOX", "INBOX"], "calendar": false])
        #expect(output.structured?["mail"]?["folders"]?.arrayValue?.count == 1)
        #expect(mail.calls == ["connect", "status INBOX"])
    }

    @Test(
        arguments: [
            ["cursor": "c1.not-a-cursor"], ["cursor": ""], ["folders": []],
            ["folders": ["a", "b", "c", "d", "e", "f"]], ["limit": 0], ["limit": 101],
            ["timeZone": "Nope/Nope"], ["timeZone": "GMT+5"], ["timeZone": " "],
        ] as [JSONObject])
    func refusesBadArgumentsBeforeConnecting(_ arguments: JSONObject) async throws {
        let mail = FakeMail()
        let calendar = FakeCalendar()
        let output = try await tester(mail: mail, calendar: calendar).call("account_list_changes", arguments)
        #expect(output.isError)
        #expect(mail.calls.isEmpty && calendar.calls.isEmpty)
        if arguments["cursor"] == "c1.not-a-cursor" {
            #expect(text(output) == ChangeCursor.Invalid.message)
        }
    }

    @Test func givesNoCursorWhenTheMailSearchIsRefused() async throws {
        let mail = FakeMail(
            states: [MailboxState(path: "INBOX", uidValidity: 1, uidNext: 9)],
            failure: .unavailable(.init(code: "SEARCH_REFUSED")))
        let tester = tester(mail: mail)
        let cursor = ChangeCursor(issued: 1, mail: ["INBOX": .init(v: "1", n: 5)])
        let output = try await tester.call(
            "account_list_changes", ["cursor": .string(try cursor.encoded())])
        #expect(output.isError)
        #expect(output.structured == nil)
        #expect(text(output).contains("refused the mail search"))
        #expect(tester.logged.contains { $0.contains("SEARCH_REFUSED") })
        #expect(tester.authFailures == 0)
    }

    @Test func pointsAtTheFolderListForAnUnknownFolder() async throws {
        let output = try await tester().call("account_list_changes", ["folders": ["Nope"]])
        #expect(output.isError)
        #expect(text(output).contains("mail_list_folders"))
    }

    @Test func reportsRejectedCredentialsOnceWhenBothSidesRejectThem() async throws {
        let tester = tester(
            mail: FakeMail(failure: .authenticationRejected),
            calendar: FakeCalendar(failure: .authenticationRejected))
        let output = try await tester.call("account_list_changes")
        #expect(output.isError)
        #expect(text(output).contains("rejected the Apple ID or app-specific password"))
        #expect(tester.authFailures == 1)
        #expect(!tester.logHoldsCredentials)
        #expect(!text(output).contains(ToolTester.appPassword) && !text(output).contains(ToolTester.appleID))
    }

    // MARK: Identity

    @Test func tellsWhoTheAccountIs() async throws {
        let owner = CalendarPrincipal(
            displayName: "Sam Example", emails: ["sam@icloud.com", "sam@example.com"])
        let output = try await tester(calendar: FakeCalendar(owner: owner)).call("account_get_identity")
        #expect(
            output.structured == [
                "displayName": "Sam Example", "email": "sam@icloud.com",
                "emails": ["sam@icloud.com", "sam@example.com"],
            ])
        let unknown = try await tester().call("account_get_identity")
        #expect(unknown.structured == ["displayName": .null, "email": .null, "emails": []])
    }

    @Test func identityReportsRejectedCredentials() async throws {
        let tester = tester(calendar: FakeCalendar(failure: .authenticationRejected))
        let output = try await tester.call("account_get_identity")
        #expect(output.isError)
        #expect(tester.authFailures == 1)
        #expect(!tester.logHoldsCredentials)
    }

    // MARK: Connection checks

    @Test func showsTheMailCheckStepByStep() async throws {
        let diagnosis = MailDiagnosis(
            ok: true, host: "imap.mail.me.com", port: 993, authenticated: true,
            steps: [
                DiagnosisStep(
                    step: "status INBOX", ok: true, elapsed: .microseconds(1600), detail: "1 messages")
            ],
            server: MailServerInfo(capabilities: ["UIDPLUS", "IDLE"], name: "Fake IMAP"))
        let output = try await tester(mail: FakeMail(diagnosis: diagnosis)).call("account_diagnose_mail")
        #expect(
            output.structured == [
                "ok": true, "host": "imap.mail.me.com", "port": 993, "tls": true, "authenticated": true,
                "steps": [["step": "status INBOX", "ok": true, "ms": 2, "detail": "1 messages"]],
                "capabilities": ["IDLE", "UIDPLUS"],
                "server": ["name": "Fake IMAP", "vendor": .null, "version": .null],
            ])
    }

    @Test func aRejectionInACheckIsReportedOnceAndStillAnswers() async throws {
        let rejected = DiagnosisStep(
            step: "log in", ok: false, elapsed: .zero, error: "rejected", credentialsRejected: true)
        let mail = tester(
            mail: FakeMail(
                diagnosis: MailDiagnosis(
                    ok: false, host: "imap.mail.me.com", port: 993, authenticated: false, steps: [rejected])))
        let output = try await mail.call("account_diagnose_mail")
        #expect(!output.isError)
        #expect(output.structured?["server"] == .null)
        #expect(output.structured?["steps"]?[0]?["error"] == "rejected")
        #expect(mail.authFailures == 1)

        let dav = tester(
            calendar: FakeCalendar(
                diagnosis: DAVDiagnosis(ok: false, host: "caldav.icloud.com", steps: [rejected])),
            contacts: FakeContacts(
                diagnosis: DAVDiagnosis(ok: false, host: "contacts.icloud.com", steps: [rejected])))
        #expect(try await dav.call("account_diagnose_dav").isError == false)
        #expect(dav.authFailures == 1)
        #expect(!dav.logHoldsCredentials)
    }

    @Test func checksCalendarsAndContacts() async throws {
        let calendar = FakeCalendar(
            diagnosis: DAVDiagnosis(
                ok: true, host: "caldav.icloud.com", homeHost: "p42-caldav.icloud.com", steps: []))
        let contacts = FakeContacts(
            diagnosis: DAVDiagnosis(ok: false, host: "contacts.icloud.com", steps: []))
        let tester = tester(calendar: calendar, contacts: contacts)
        let output = try await tester.call("account_diagnose_dav")
        #expect(
            output.structured == [
                "ok": false,
                "services": [
                    [
                        "service": "caldav", "ok": true, "host": "caldav.icloud.com",
                        "homeHost": "p42-caldav.icloud.com", "steps": [],
                    ],
                    [
                        "service": "carddav", "ok": false, "host": "contacts.icloud.com",
                        "homeHost": .null, "steps": [],
                    ],
                ],
            ])
        #expect(tester.authFailures == 0)
    }
}
