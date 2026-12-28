public import ICloudCalendar

extension CalendarAdvice {
    /// Next steps that name the calendar tools. Give this to the provider the tools use, so iCloud
    /// Calendar's errors point at them.
    public static let tools = CalendarAdvice(
        listCalendars: "Use calendar_list_calendars to find the ids.",
        findCalendar: "Use calendar_list_calendars to find the id.",
        nameCalendar: "Pass calendarId from calendar_list_calendars.",
        findEvents: "Use calendar_list_events or calendar_search_events to find ids.",
        findOccurrence: "Use the recurrenceId from calendar_list_events.",
        listAttachments: "Use calendar_get_event to list them.",
        checkEvent: "Check the event with calendar_get_event before trying again.",
        answerInvitation: "Use calendar_respond_to_invitation to accept, decline or reply maybe."
    )
}
