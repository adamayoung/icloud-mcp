public import Foundation
public import ICloudCalendar
public import ICloudContacts
import ICloudCore
public import ICloudMail
import JSONKit
public import MCPToolKit
import ServerSupport

/// Tools that span mail, calendar and contacts: what changed since an earlier call, who the
/// credentials belong to, and connection checks. All of them only read.
public struct AccountTools: ToolModule {
    public let name = "account"
    private let mail: any MailConnecting
    private let calendar: any CalendarProviding
    private let contacts: any ContactsProviding
    private let now: @Sendable () -> Date

    public init(
        mail: any MailConnecting,
        calendar: any CalendarProviding,
        contacts: any ContactsProviding,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.mail = mail
        self.calendar = calendar
        self.contacts = contacts
        self.now = now
    }

    private static let maxFolders = 5

    private enum Args {
        static let cursor = Parameter.optional(
            "cursor", .string(min: 1, max: ChangeCursor.maxLength),
            "The `cursor` from the previous call. Omit to start a new baseline.")
        static let folders = Parameter.defaulted(
            "folders", .array(of: .string(min: 1, max: 512), min: 1, max: maxFolders), ["INBOX"],
            "Mail folders to watch, as paths from mail_list_folders (up to \(maxFolders)). The cursor "
                + "tracks exactly these; a folder not in the cursor starts a baseline.")
        static let mail = Parameter.defaulted("mail", .boolean, true, "Include new mail.")
        static let calendar = Parameter.defaulted(
            "calendar", .boolean, true, "Include calendar changes.")
        static let limit = Parameter.defaulted(
            "limit", .integer(1...100), 20,
            "Most messages per folder and events per calendar to list in full.")
        static let timeZone = Parameter.optional(
            "timeZone", .timeZone, "IANA time zone to show event times in. Defaults to each event’s own.")
    }

    public var tools: [ToolDefinition] {
        [
            .read(
                "account_list_changes", title: "What changed since",
                description: "Report new mail and calendar changes since an earlier call. Call it first "
                    + "without `cursor`: that sets a baseline and returns a cursor. Pass that cursor next "
                    + "time to get mail that arrived in the watched folders (sender, subject, date, "
                    + "mailing-list flag; never bodies) and, per calendar, events added, changed or "
                    + "removed. Every call returns a fresh cursor to use next. A folder or calendar in "
                    + "state \"reset\" could not be compared (iCloud rebuilt its ids) and starts again "
                    + "from now. Never marks mail read.",
                parameters: [
                    Args.cursor, Args.folders, Args.mail, Args.calendar, Args.limit, Args.timeZone,
                ],
                handler: listChanges),
            .read(
                "account_get_identity", title: "Who am I",
                description: "Show who the credentials belong to, as iCloud describes the account: its "
                    + "display name and email addresses (preferred first). Useful to check which account a "
                    + "connection is using."
            ) { _, context in
                let principal = try await calendar.reader(for: context.credentials).principal()
                return .json([
                    "displayName": JSON(principal.displayName),
                    "email": JSON(principal.emails.first),
                    "emails": JSON(principal.emails),
                ])
            },
            .read(
                "account_diagnose_mail", title: "Check the mail connection",
                description: "Check iCloud Mail (IMAP) step by step: TLS connect and login, folder "
                    + "listing and INBOX status, with timings, plus the server’s capabilities. Each failed "
                    + "step says why (rejected credentials, DNS, timeout...). Changes nothing."
            ) { _, context in
                let diagnosis = await mail.diagnose(context.credentials)
                context.reportRejection(in: diagnosis.steps)
                return .json(diagnosis.json)
            },
            .read(
                "account_diagnose_dav", title: "Check the calendar and contacts connections",
                description: "Check iCloud CalDAV (calendars) and CardDAV (contacts) discovery step by "
                    + "step: principal, home collection and the shard host it lives on, and a calendar "
                    + "listing, with timings. Each failed step says why. Changes nothing."
            ) { _, context in
                async let calDAV = calendar.reader(for: context.credentials).diagnose()
                async let cardDAV = contacts.reader(for: context.credentials).diagnose()
                let (events, people) = await (calDAV, cardDAV)
                context.reportRejection(in: events.steps + people.steps)
                return .json([
                    "ok": JSON(events.ok && people.ok),
                    "services": [events.json(service: "caldav"), people.json(service: "carddav")],
                ])
            },
        ]
    }

    public func message(for error: any Error) -> String? {
        switch error {
        case is ChangeCursor.Invalid:
            ChangeCursor.Invalid.message
        case ICloudError.unavailable(let upstream) where upstream.code == "SEARCH_REFUSED":
            "iCloud refused the mail search, so there may be messages that are not shown. Try again in "
                + "a moment, or with simpler filters."
        default:
            nil
        }
    }

    private func listChanges(
        _ arguments: ToolArguments, _ context: ToolContext
    ) async throws -> ToolOutput {
        let cursor = try arguments[Args.cursor].map { try ChangeCursor(decoding: $0) }
        let limit = try arguments[Args.limit]
        let timeZone = try arguments[Args.timeZone]
        let folders = try arguments[Args.folders].reduce(into: [String]()) { unique, path in
            if !unique.contains(path) { unique.append(path) }
        }
        let wantsMail = try arguments[Args.mail]
        let wantsCalendar = try arguments[Args.calendar]

        async let newMail =
            wantsMail
            ? mail.withReadSession(context.credentials) { session in
                try await MailChanges(in: folders, since: cursor, limit: limit, session)
            } : nil
        async let events =
            wantsCalendar
            ? CalendarFeed(
                since: cursor, limit: limit, timeZone: timeZone,
                calendar.reader(for: context.credentials)) : nil
        // One error, and so at most one reported sign-in failure, even when both fail.
        let (mailChanges, calendarChanges) = try await (newMail, events)

        // A section that was switched off keeps its old state, so it can be switched back on.
        let next = ChangeCursor(
            issued: Int((now().timeIntervalSince1970 * 1000).rounded(.down)),
            mail: mailChanges?.next ?? cursor?.mail,
            calendars: calendarChanges?.next ?? cursor?.calendars)
        return .json([
            "since": JSON(cursor?.issuedAt.iso8601Milliseconds),
            "baseline": JSON(cursor == nil),
            "cursor": JSON(try next.encoded()),
            "mail": mailChanges?.json,
            "calendar": calendarChanges?.json,
        ])
    }
}
