public import ICloudCore

/// A new event. It never has attendees, so creating one emails nobody.
public struct NewEvent: Sendable, Equatable {
    public var title: String
    /// `YYYY-MM-DD` for all-day, or ISO 8601 date and time.
    public var start: String
    public var end: String?
    public var allDay: Bool?
    public var timeZone: String?
    public var location: String?
    public var description: String?
    public var availability: EventAvailability?
    public var alarmMinutesBefore: [Int]?
    public var recurrenceRule: String?

    public init(
        title: String,
        start: String,
        end: String? = nil,
        allDay: Bool? = nil,
        timeZone: String? = nil,
        location: String? = nil,
        description: String? = nil,
        availability: EventAvailability? = nil,
        alarmMinutesBefore: [Int]? = nil,
        recurrenceRule: String? = nil
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
        self.location = location
        self.description = description
        self.availability = availability
        self.alarmMinutesBefore = alarmMinutesBefore
        self.recurrenceRule = recurrenceRule
    }
}

/// What to change on an event. Nil and `.keep` leave a field as it is; `.clear` removes it.
public struct EventChanges: Sendable, Equatable {
    public var title: String?
    public var start: String?
    public var end: String?
    public var allDay: Bool?
    public var timeZone: String?
    public var location: Change<String>
    public var description: Change<String>
    public var availability: EventAvailability?
    /// Replaces the event's reminders; an empty list removes them.
    public var alarmMinutesBefore: [Int]?
    /// Only on the whole series, never on one occurrence.
    public var recurrenceRule: Change<String>

    public init(
        title: String? = nil,
        start: String? = nil,
        end: String? = nil,
        allDay: Bool? = nil,
        timeZone: String? = nil,
        location: Change<String> = .keep,
        description: Change<String> = .keep,
        availability: EventAvailability? = nil,
        alarmMinutesBefore: [Int]? = nil,
        recurrenceRule: Change<String> = .keep
    ) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
        self.location = location
        self.description = description
        self.availability = availability
        self.alarmMinutesBefore = alarmMinutesBefore
        self.recurrenceRule = recurrenceRule
    }
}

/// The parts of an event a write can change, as previews show them.
public struct EventView: Sendable, Equatable {
    public var title: String?
    public var time: EventTime
    public var location: String?
    public var description: String?
    public var availability: EventAvailability
    public var alarms: [EventAlarm]
    public var recurrenceRule: String?

    public init(
        title: String? = nil,
        time: EventTime,
        location: String? = nil,
        description: String? = nil,
        availability: EventAvailability,
        alarms: [EventAlarm],
        recurrenceRule: String? = nil
    ) {
        self.title = title
        self.time = time
        self.location = location
        self.description = description
        self.availability = availability
        self.alarms = alarms
        self.recurrenceRule = recurrenceRule
    }
}

/// A reply to an invitation.
public enum InvitationReply: String, Sendable, Equatable, CaseIterable {
    case accepted
    case tentative
    case declined
}

/// What a calendar write needs to know about the caller.
public struct EventWriteOptions: Sendable, Equatable {
    /// The IANA zone for times when neither the caller nor the event names one. Nil means the
    /// calendar's own zone, or UTC when it has none with an IANA name.
    public var defaultTimeZone: String?
    /// The zone a floating recurrence id was listed in.
    public var listedTimeZone: String?
    /// More addresses of the account owner, so an event they organised under an alias counts as theirs.
    public var myEmails: [String]

    public init(
        defaultTimeZone: String? = nil,
        listedTimeZone: String? = nil,
        myEmails: [String] = []
    ) {
        self.defaultTimeZone = defaultTimeZone
        self.listedTimeZone = listedTimeZone
        self.myEmails = myEmails
    }
}

/// An occurrence changed on its own earlier that keeps its own value for some fields when the series
/// changes.
public struct KeptOccurrence: Sendable, Equatable {
    public var recurrenceID: String
    public var keeps: [String]

    public init(
        recurrenceID: String,
        keeps: [String]
    ) {
        self.recurrenceID = recurrenceID
        self.keeps = keeps
    }
}

/// A calendar write that has been worked out but not made.
///
/// Planning reads the current resource and builds the new `.ics`, and changes nothing. The preview
/// shows `before`, `after`, `version` and `notifies`; ``CalendarWriting/commit(_:)`` then sends one
/// conditional PUT or DELETE against `version`, so an event edited meanwhile is not overwritten.
/// Planning the same change twice gives an equal plan, so a confirm token can be bound to it.
public struct PlannedEventWrite: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case create
        case update
        case delete
        case reply
    }

    /// What the write acts on: a one-off event, a whole series, or one occurrence of a series.
    public enum Scope: String, Sendable, Equatable {
        case event
        case series
        case occurrence
    }

    public var kind: Kind
    public var id: EventID
    /// The calendar the event is in.
    public var calendarID: String
    public var calendarName: String?
    public var scope: Scope
    /// Set when the write acts on one occurrence of a series.
    public var recurrenceID: String?
    /// The ETag the plan was made against. Nil when creating.
    public var version: String?
    /// The event as it is now. Nil when creating.
    public var before: EventView?
    /// The event as it would be. Nil when the whole resource is deleted.
    public var after: EventView?
    /// The names of the fields that differ between `before` and `after`.
    public var changed: [String]
    /// The addresses iCloud will email about this write, because the user organised an event with
    /// attendees. Previews must list them.
    public var notifies: [String]
    public var keptOccurrences: [KeptOccurrence]
    /// For a reply: who sent the invitation, the owner's reply now (nil when they could not be
    /// found among the attendees) and the reply that would be saved.
    public var organizer: EventPerson?
    public var replyFrom: String?
    public var reply: InvitationReply?
    /// The resource that would be written. Nil when the whole resource is deleted. Never shown to a
    /// model or logged.
    public var iCalendar: String?

    public init(
        kind: Kind,
        id: EventID,
        calendarID: String = "",
        calendarName: String? = nil,
        scope: Scope = .event,
        recurrenceID: String? = nil,
        version: String? = nil,
        before: EventView? = nil,
        after: EventView? = nil,
        changed: [String] = [],
        notifies: [String] = [],
        keptOccurrences: [KeptOccurrence] = [],
        organizer: EventPerson? = nil,
        replyFrom: String? = nil,
        reply: InvitationReply? = nil,
        iCalendar: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.calendarID = calendarID
        self.calendarName = calendarName
        self.scope = scope
        self.organizer = organizer
        self.replyFrom = replyFrom
        self.reply = reply
        self.recurrenceID = recurrenceID
        self.version = version
        self.before = before
        self.after = after
        self.changed = changed
        self.notifies = notifies
        self.keptOccurrences = keptOccurrences
        self.iCalendar = iCalendar
    }
}

/// What a committed calendar write left behind.
public struct EventWriteResult: Sendable, Equatable {
    public var id: EventID
    /// The resource's new ETag, when iCloud reports it. Nil after a delete.
    public var version: String?

    public init(
        id: EventID,
        version: String? = nil
    ) {
        self.id = id
        self.version = version
    }
}
