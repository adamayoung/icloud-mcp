import JSONKit
import MCPToolKit

/// A day of the week, as `workingDays` names it. The order is the one `Date` counts in: Sunday is 0.
enum Weekday: String, CaseIterable, Sendable, JSONRepresentable {
    case sun, mon, tue, wed, thu, fri, sat

    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// The arguments of the calendar tools, as the TypeScript server describes them.
enum CalendarParameters {
    static let maxRangeDays = 366
    static let defaultLimit = 250

    private static let timeZoneText =
        "IANA time zone (e.g. Europe/London) to show times in, and to read dates and times without an "
        + "offset in. Defaults to each event’s own zone for display and UTC for input."
    private static let clockPattern = #"^(?:[01]\d|2[0-3]):[0-5]\d$|^24:00$"#

    static let start = Parameter.required(
        "start", .string(max: 64), "Range start, inclusive: ISO 8601 date (2026-12-03) or date-time.")
    static let end = Parameter.required(
        "end", .string(max: 64),
        "Range end, exclusive: ISO 8601 date or date-time. A date means the start of that day, so "
            + "use the next day to include a whole day.")
    static let calendarIDs = Parameter.optional(
        "calendarIds", .array(of: .string(max: 255), max: 100),
        "Calendar ids from calendar_list_calendars. Defaults to all calendars.")
    static let timeZone = Parameter.optional("timeZone", .timeZone, timeZoneText)
    static let myEmails = Parameter.optional(
        "myEmails", .array(of: .email(max: 254), max: 20),
        "Other email addresses that are you, used to find your reply (`myResponse`) on invitations, "
            + "e.g. a work address that a subscribed work calendar invites you as. Your iCloud "
            + "addresses are always included, and a subscribed calendar’s owner is usually inferred.")
    static let limit = Parameter.optional(
        "limit", .integer(1...1000), "Maximum occurrences to return (default \(defaultLimit)).")
    static let query = Parameter.required(
        "query", .string(min: 1, max: 256, trimmed: true),
        "Text to look for, e.g. \"dentist\" or \"alex@example.com\".")

    // MARK: Free time

    static let durationMinutes = Parameter.required(
        "durationMinutes", .integer(5...1440), "Shortest free slot worth returning, in minutes.")
    static let slotTimeZone = Parameter.required(
        "timeZone", .timeZone,
        "IANA time zone (e.g. Europe/London) that working hours, dates and date-times "
            + "without an offset are read in, and that slots are shown in.")
    static let workdayStart = Parameter.defaulted(
        "workdayStart", .string(pattern: clockPattern, message: "Must be HH:MM, e.g. 09:00"), "09:00",
        "Start of the working day, HH:MM local time. 00:00 for the whole day.")
    static let workdayEnd = Parameter.defaulted(
        "workdayEnd", .string(pattern: clockPattern, message: "Must be HH:MM, e.g. 17:30"), "17:00",
        "End of the working day, HH:MM local time. 24:00 for midnight.")
    static let workingDays = Parameter.defaulted(
        "workingDays", .array(of: .choice(of: Weekday.self), min: 1, max: 7), [.mon, .tue, .wed, .thu, .fri],
        "Days of the week to look in. Defaults to Monday to Friday.")
    static let includeAllDayEvents = Parameter.defaulted(
        "includeAllDayEvents", .boolean, true,
        "Count busy all-day events (leave, trips) as blocking the whole day. All-day "
            + "events marked free, such as most birthdays and holidays, never block. Set to "
            + "false to ignore all-day events entirely.")
    static let tentativeIsBusy = Parameter.defaulted(
        "tentativeIsBusy", .boolean, false,
        "Count invitations you answered maybe as busy. By default they don’t block and "
            + "are listed on the slots they overlap instead.")
    static let slotLimit = Parameter.defaulted(
        "limit", .integer(1...500), 50, "Maximum slots to return.")

    // MARK: One event

    static let eventID = Parameter.required(
        "eventId", .string(max: 600), "The event id from calendar_list_events.")
    static let recurrenceID = Parameter.optional(
        "recurrenceId", .string(max: 64), "The occurrence’s recurrenceId from calendar_list_events.")
    static let attachmentRecurrenceID = Parameter.optional(
        "recurrenceId", .string(max: 64), "The occurrence’s recurrenceId, as passed to calendar_get_event.")
    static let index = Parameter.required(
        "index", .integer(1...1000), "The attachment’s index from calendar_get_event.")
    static let maxChars = Parameter.defaulted(
        "maxChars", .integer(100...200_000), 50_000,
        "For text and PDFs: truncate the text after this many characters.")

    // MARK: Writes

    enum Availability: String, CaseIterable, Sendable, JSONRepresentable {
        case busy, free
    }

    enum Response: String, CaseIterable, Sendable, JSONRepresentable {
        case accepted, tentative, declined
    }

    private static let maxAlarmMinutes = 4 * 7 * 24 * 60
    private static let listedTimeZoneText =
        "The timeZone you listed events with, if any, so a floating event’s recurrenceId matches. "
        + "Defaults to UTC."
    private static let alarmsText =
        "Reminders, as minutes before the start (0 = at the start), e.g. [15] or [1440, 30]. "
        + "Replaces any existing alerts; [] removes them all."
    private static let ruleText =
        "iCalendar RRULE for a repeating event, e.g. FREQ=WEEKLY;BYDAY=MO or "
        + "FREQ=MONTHLY;BYMONTHDAY=1;COUNT=6. DAILY, WEEKLY, MONTHLY or YEARLY."
    private static let alarmsType = SchemaType.array(of: .integer(0...maxAlarmMinutes), max: 5)

    static let writeEventID = eventID
    static let writeRecurrenceID = Parameter.optional(
        "recurrenceId", .string(max: 64),
        "The occurrence’s recurrenceId from calendar_list_events, to change only that occurrence of "
            + "a recurring event. Leave out to change the whole series (or a one-off event).")
    static let listedZone = Parameter.optional("timeZone", .timeZone, listedTimeZoneText)
    static let organizerEmails = Parameter.optional(
        "myEmails", .array(of: .email(max: 254), max: 20),
        "Other addresses that are you, if you organized the event under one that isn’t on your "
            + "iCloud account (e.g. a custom domain).")

    static let calendarID = Parameter.required(
        "calendarId", .string(max: 255), "Calendar id from calendar_list_calendars, e.g. home.")
    static let newTitle = Parameter.required(
        "title", .string(min: 1, max: 500, trimmed: true), "The event title.")
    static let newStart = Parameter.required(
        "start", .string(max: 64),
        "Start: ISO 8601 date-time (2026-12-03T09:00, read in timeZone, or with Z or an "
            + "offset), or a date (2026-12-03) for an all-day event.")
    static let newEnd = Parameter.optional(
        "end", .string(max: 64),
        "End, exclusive. Defaults to one hour after start, or the next day for all-day "
            + "events (end is the day after the last day).")
    static let newAllDay = Parameter.optional(
        "allDay", .boolean, "All-day event. Defaults to true when start is a date without a time.")
    static let newTimeZone = Parameter.optional(
        "timeZone", .timeZone,
        "IANA zone the event is in (e.g. Europe/London), and that times without an offset are "
            + "read in. Defaults to the calendar’s zone, else UTC. Ignored for all-day events.")
    static let newLocation = Parameter.optional("location", .string(max: 1000), "Where it is.")
    static let newDescription = Parameter.optional("description", .string(max: 10_000), "Notes.")
    static let newAvailability = Parameter.optional(
        "availability", .choice(of: Availability.self),
        "Show as busy or free. Defaults to busy, or free for all-day events.")
    static let alarms = Parameter.optional("alarmMinutesBefore", alarmsType, alarmsText)
    static let newRule = Parameter.optional("recurrenceRule", .string(max: 500), ruleText)

    static let title = Parameter.optional("title", .string(min: 1, max: 500, trimmed: true), "New title.")
    static let changedStart = Parameter.optional(
        "start", .string(max: 64),
        "New start (ISO 8601 date-time, or a date for all-day). Without end, the event keeps its length.")
    static let changedEnd = Parameter.optional(
        "end", .string(max: 64), "New end, exclusive. Without start, the start stays.")
    static let allDay = Parameter.optional(
        "allDay", .boolean, "Switch between all-day and timed; pass start (and end) with it.")
    static let movedTimeZone = Parameter.optional(
        "timeZone", .timeZone,
        "IANA zone to move the event into, and that times without an offset are read in. "
            + "Defaults to the event’s own zone. To match a recurrenceId, use listedTimeZone.")
    static let listedTimeZone = Parameter.optional(
        "listedTimeZone", .timeZone, "\(listedTimeZoneText) Doesn’t move the event: use timeZone for that.")
    static let location = Parameter.clearable("location", .string(max: 1000), "New location; null clears it.")
    static let description = Parameter.clearable(
        "description", .string(max: 10_000), "New notes; null clears them.")
    static let availability = Parameter.optional(
        "availability", .choice(of: Availability.self), "Show as busy or free.")
    static let rule = Parameter.clearable(
        "recurrenceRule", .string(max: 500).described(ruleText),
        "New repeat rule for the whole series (e.g. FREQ=WEEKLY;BYDAY=TU), or null to stop "
            + "it repeating, which also drops its changed and cancelled occurrences.")

    static let response = Parameter.required(
        "response", .choice(of: Response.self), "Your reply: accepted, tentative (maybe) or declined.")
    static let invitedEmails = Parameter.optional(
        "myEmails", .array(of: .email(max: 254), max: 20),
        "Other addresses that are you, if you were invited under one that isn’t on your iCloud account.")
}
