/// The "what to do next" sentences in this module's error messages.
///
/// Calendar knows what went wrong; whoever shows the message knows what its caller can do about it.
/// A layer with named operations (the MCP tools) passes its own wording, so nothing here names a
/// tool. ``plain`` is for callers with nothing to name.
public struct CalendarAdvice: Sendable, Equatable {
    /// After "unknown calendar id(s)".
    public var listCalendars: String
    /// After "no calendar with this id" on a write.
    public var findCalendar: String
    /// The whole message when a new event names no calendar.
    public var nameCalendar: String
    /// After "no event with this id".
    public var findEvents: String
    /// After "the event has no such occurrence" on a write.
    public var findOccurrence: String
    /// After "the event has no attachment with that index".
    public var listAttachments: String
    /// After a write iCloud did not confirm.
    public var checkEvent: String
    /// After "this is someone else's invitation, so it can't be changed or deleted".
    public var answerInvitation: String

    public init(
        listCalendars: String, findCalendar: String, nameCalendar: String, findEvents: String,
        findOccurrence: String, listAttachments: String, checkEvent: String, answerInvitation: String
    ) {
        self.listCalendars = listCalendars
        self.findCalendar = findCalendar
        self.nameCalendar = nameCalendar
        self.findEvents = findEvents
        self.findOccurrence = findOccurrence
        self.listAttachments = listAttachments
        self.checkEvent = checkEvent
        self.answerInvitation = answerInvitation
    }

    public static let plain = CalendarAdvice(
        listCalendars: "List the calendars to find the ids.",
        findCalendar: "List the calendars to find the id.",
        nameCalendar: "Name the calendar the event goes in, by its id.",
        findEvents: "List or search the events to find ids.",
        findOccurrence: "Use the occurrence’s id from a listing of the events.",
        listAttachments: "Read the event to list them.",
        checkEvent: "Read the event again before trying again.",
        answerInvitation: "Reply to the invitation instead to accept, decline or say maybe."
    )
}
