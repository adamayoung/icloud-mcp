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
}
