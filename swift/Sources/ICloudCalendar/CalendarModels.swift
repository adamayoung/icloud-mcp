public import Foundation

/// Identifies one event resource: `<calendar id>/<resource>.ics`, stable across calls. One
/// occurrence of a recurring event is this plus a recurrence id.
public struct EventID: Sendable, Hashable, RawRepresentable {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// The address of a subscribed calendar's feed, as iCloud gives it. It holds a secret token, so
/// every way of turning it into text is redacted. Read `href` only to fetch the feed.
public struct FeedURL: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let box: Box

    public init(_ url: URL) {
        box = Box(href: url.absoluteString)
    }

    /// The address as text, which may not be a usable URL.
    public init(href: String) {
        box = Box(href: href)
    }

    public var href: String { box.href }

    public var description: String { "FeedURL([REDACTED])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func == (lhs: FeedURL, rhs: FeedURL) -> Bool { lhs.box.href == rhs.box.href }

    private final class Box: Sendable, CustomReflectable {
        let href: String

        init(href: String) {
            self.href = href
        }

        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
    }
}

/// A calendar under the user's calendar home.
public struct CalendarCollection: Sendable, Equatable {
    /// The last path segment of the calendar's URL, which is what callers pass back.
    public var id: String
    public var displayName: String?
    public var description: String?
    /// `#RRGGBB`.
    public var color: String?
    /// The IANA zone the calendar defaults to.
    public var timeZone: String?
    /// Component types the calendar holds, such as `VEVENT` or `VTODO`.
    public var components: [String]
    /// Whether the user can only read it (shared or subscribed calendars).
    public var readOnly: Bool
    /// Set for a subscribed (webcal) calendar, whose events come from fetching its feed.
    public var subscription: Subscription?
    /// Changes whenever anything in the calendar changes (RFC 6578).
    public var syncToken: String?

    public struct Subscription: Sendable, Equatable {
        /// Nil when iCloud gives no usable feed address.
        public var feed: FeedURL?

        public init(feed: FeedURL?) {
            self.feed = feed
        }
    }

    /// Whether the calendar holds events (rather than only reminders). One that does not say what
    /// it holds counts.
    public var holdsEvents: Bool { components.isEmpty || components.contains("VEVENT") }

    public init(
        id: String,
        displayName: String? = nil,
        description: String? = nil,
        color: String? = nil,
        timeZone: String? = nil,
        components: [String],
        readOnly: Bool,
        subscription: Subscription? = nil,
        syncToken: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.color = color
        self.timeZone = timeZone
        self.components = components
        self.readOnly = readOnly
        self.subscription = subscription
        self.syncToken = syncToken
    }
}

/// The signed-in user, as iCloud describes them.
public struct CalendarPrincipal: Sendable, Equatable {
    public var displayName: String?
    /// Their calendar addresses without `mailto:`, preferred one first.
    public var emails: [String]

    public init(
        displayName: String? = nil,
        emails: [String]
    ) {
        self.displayName = displayName
        self.emails = emails
    }
}

/// When an event is.
public struct EventTime: Sendable, Equatable {
    /// `YYYY-MM-DD` for all-day; otherwise ISO 8601 with an offset, or with none if floating.
    public var start: String
    /// Exclusive. For all-day events, the day after the last day.
    public var end: String
    public var allDay: Bool
    /// The event's IANA zone. Nil for all-day and floating events, and for a zone with no IANA name.
    public var timeZone: String?

    public init(
        start: String,
        end: String,
        allDay: Bool,
        timeZone: String? = nil
    ) {
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
    }
}

/// One event or one occurrence of a recurring event.
public struct EventSummary: Sendable, Equatable {
    public var id: EventID
    public var calendarID: String
    public var calendarName: String?
    /// Nil for an event that has no UID, which a broken file can hold.
    public var uid: String?
    /// Identifies one occurrence of a recurring event. Pass it back to read or change that occurrence.
    public var recurrenceID: String?
    public var recurring: Bool
    public var title: String?
    public var time: EventTime
    public var location: String?
    public var status: String?
    /// The account owner's reply to an invitation: `accepted`, `tentative`, `declined`, `needs-action`,
    /// `delegated`, or `organizer` when they sent it. Nil when the event is not an invitation or the
    /// owner could not be matched.
    public var myResponse: String?

    public init(
        id: EventID,
        calendarID: String,
        calendarName: String? = nil,
        uid: String?,
        recurrenceID: String? = nil,
        recurring: Bool,
        title: String? = nil,
        time: EventTime,
        location: String? = nil,
        status: String? = nil,
        myResponse: String? = nil
    ) {
        self.id = id
        self.calendarID = calendarID
        self.calendarName = calendarName
        self.uid = uid
        self.recurrenceID = recurrenceID
        self.recurring = recurring
        self.title = title
        self.time = time
        self.location = location
        self.status = status
        self.myResponse = myResponse
    }
}

/// An organizer or attendee.
public struct EventPerson: Sendable, Hashable {
    public var name: String?
    public var email: String?

    public init(
        name: String? = nil,
        email: String? = nil
    ) {
        self.name = name
        self.email = email
    }
}

/// Someone invited to an event.
public struct EventAttendee: Sendable, Hashable {
    public var person: EventPerson
    public var role: String?
    public var status: String?

    public init(
        person: EventPerson,
        role: String? = nil,
        status: String? = nil
    ) {
        self.person = person
        self.role = role
        self.status = status
    }
}

/// One reminder on an event.
public struct EventAlarm: Sendable, Hashable {
    /// `display`, `audio`, `email`... lower case, or nil when the alarm does not say.
    public var action: String?
    /// For a relative trigger, minutes before `relativeTo` (negative means after it). Nil for an
    /// absolute trigger. A trigger counted in seconds gives a fraction.
    public var minutesBefore: Double?
    /// What a relative trigger counts from.
    public var relativeTo: Anchor?
    /// For an absolute trigger, the instant it fires.
    public var at: Date?

    public enum Anchor: String, Sendable, Hashable {
        case start
        case end
    }

    public init(
        action: String? = nil,
        minutesBefore: Double? = nil,
        relativeTo: Anchor? = nil,
        at: Date? = nil
    ) {
        self.action = action
        self.minutesBefore = minutesBefore
        self.relativeTo = relativeTo
        self.at = at
    }
}

/// One file attached to an event.
public struct EventAttachment: Sendable, Equatable {
    /// 1-based position among the event's attachments.
    public var index: Int
    public var filename: String?
    public var mimeType: String?
    /// Size in bytes, when the event says or the data is inline.
    public var size: Int?
    public var source: Source
    /// The address of a `link` attachment. Nil for the others.
    public var url: String?

    public enum Source: String, Sendable, Equatable {
        /// The file is stored in the event.
        case inline
        /// A file uploaded to iCloud Calendar (an RFC 8607 managed attachment).
        case icloud
        /// A link to somewhere else, which is never downloaded.
        case link
    }

    public init(
        index: Int,
        filename: String? = nil,
        mimeType: String? = nil,
        size: Int? = nil,
        source: Source,
        url: String? = nil
    ) {
        self.index = index
        self.filename = filename
        self.mimeType = mimeType
        self.size = size
        self.source = source
        self.url = url
    }
}

/// Whether an event blocks time.
public enum EventAvailability: String, Sendable, Equatable {
    case busy
    case free
}

/// Everything about one event or occurrence.
public struct EventDetail: Sendable, Equatable {
    public var summary: EventSummary
    public var description: String?
    public var url: String?
    public var organizer: EventPerson?
    public var attendees: [EventAttendee]
    /// The RRULE as written, such as `FREQ=WEEKLY;BYDAY=MO`, on the series.
    public var recurrenceRule: String?
    public var availability: EventAvailability
    public var categories: [String]
    public var alarms: [EventAlarm]
    public var attachments: [EventAttachment]
    public var created: Date?
    public var lastModified: Date?

    public init(
        summary: EventSummary,
        description: String? = nil,
        url: String? = nil,
        organizer: EventPerson? = nil,
        attendees: [EventAttendee] = [],
        recurrenceRule: String? = nil,
        availability: EventAvailability = .busy,
        categories: [String] = [],
        alarms: [EventAlarm] = [],
        attachments: [EventAttachment] = [],
        created: Date? = nil,
        lastModified: Date? = nil
    ) {
        self.summary = summary
        self.description = description
        self.url = url
        self.organizer = organizer
        self.attendees = attendees
        self.recurrenceRule = recurrenceRule
        self.availability = availability
        self.categories = categories
        self.alarms = alarms
        self.attachments = attachments
        self.created = created
        self.lastModified = lastModified
    }
}

/// An event and the version of its resource that was read.
public struct EventRecord: Sendable, Equatable {
    public var event: EventDetail
    /// The resource's ETag. Nil for an event of a subscribed calendar, which cannot be changed.
    public var version: String?

    public init(
        event: EventDetail,
        version: String? = nil
    ) {
        self.event = event
        self.version = version
    }
}

/// Who was invited to one occurrence. Emails are lower case, without `mailto:`.
public struct EventAttendance: Sendable, Equatable {
    public var organizer: String?
    public var attendees: [Reply]
    /// For a subscribed feed, the address its owner is invited as, if it can be inferred.
    public var feedOwner: String?

    public struct Reply: Sendable, Equatable {
        public var email: String
        public var status: String

        public init(email: String, status: String) {
            self.email = email
            self.status = status
        }
    }

    public init(
        organizer: String? = nil,
        attendees: [Reply] = [],
        feedOwner: String? = nil
    ) {
        self.organizer = organizer
        self.attendees = attendees
        self.feedOwner = feedOwner
    }
}

/// An occurrence with its instants, for sorting across calendars and finding free time.
public struct ExpandedEvent: Sendable, Equatable {
    public var event: EventSummary
    public var start: Date
    public var end: Date
    /// False for events marked free or cancelled.
    public var busy: Bool
    public var attendance: EventAttendance

    public init(
        event: EventSummary,
        start: Date,
        end: Date,
        busy: Bool,
        attendance: EventAttendance = EventAttendance()
    ) {
        self.event = event
        self.start = start
        self.end = end
        self.busy = busy
        self.attendance = attendance
    }
}

/// Which occurrences to list.
public struct EventQuery: Sendable, Equatable {
    /// Occurrences that overlap this range are returned.
    public var range: Range<Date>
    /// Only these calendars. Nil means every calendar that holds events.
    public var calendarIDs: [String]?
    /// Keep only occurrences whose title, location, description, organizer, attendees or categories
    /// contain this text, ignoring case.
    public var text: String?
    /// The IANA zone to show times in. Nil keeps each event's own zone.
    public var displayTimeZone: String?
    /// The zone floating times and all-day dates are read in when filtering by range.
    public var rangeTimeZone: String
    /// More addresses of the account owner, for working out `myResponse`.
    public var myEmails: [String]

    public init(
        range: Range<Date>,
        calendarIDs: [String]? = nil,
        text: String? = nil,
        displayTimeZone: String? = nil,
        rangeTimeZone: String = "UTC",
        myEmails: [String] = []
    ) {
        self.range = range
        self.calendarIDs = calendarIDs
        self.text = text
        self.displayTimeZone = displayTimeZone
        self.rangeTimeZone = rangeTimeZone
        self.myEmails = myEmails
    }
}

/// A calendar whose events could not be read this time, such as a subscribed feed that failed.
public struct UnavailableCalendar: Sendable, Equatable {
    public var calendarID: String
    public var name: String?
    /// Why, in words that are safe to show. Never holds the feed's address.
    public var reason: String

    public init(calendarID: String, name: String? = nil, reason: String) {
        self.calendarID = calendarID
        self.name = name
        self.reason = reason
    }
}

/// An event left out because its data is malformed, such as one with no valid start.
public struct UnreadableEvent: Sendable, Equatable {
    public var calendarID: String
    public var calendarName: String?
    public var title: String?

    public init(calendarID: String, calendarName: String? = nil, title: String? = nil) {
        self.calendarID = calendarID
        self.calendarName = calendarName
        self.title = title
    }
}

/// Occurrences sorted by start, and what could not be read.
public struct EventListing: Sendable, Equatable {
    public var events: [ExpandedEvent]
    public var unavailableCalendars: [UnavailableCalendar]
    public var unreadableEvents: [UnreadableEvent]

    public init(
        events: [ExpandedEvent],
        unavailableCalendars: [UnavailableCalendar] = [],
        unreadableEvents: [UnreadableEvent] = []
    ) {
        self.events = events
        self.unavailableCalendars = unavailableCalendars
        self.unreadableEvents = unreadableEvents
    }
}

/// How to read one event.
public struct EventReadOptions: Sendable, Equatable {
    public var displayTimeZone: String?
    /// The zone a floating recurrence id was listed in.
    public var listedTimeZone: String
    public var myEmails: [String]

    public init(
        displayTimeZone: String? = nil,
        listedTimeZone: String = "UTC",
        myEmails: [String] = []
    ) {
        self.displayTimeZone = displayTimeZone
        self.listedTimeZone = listedTimeZone
        self.myEmails = myEmails
    }
}

/// The bytes of one attachment. The content is untrusted data from whoever attached it.
public struct EventAttachmentContent: Sendable, Equatable {
    public var attachment: EventAttachment
    public var data: Data
    /// What the download said it was, for a file stored in iCloud.
    public var contentType: String?

    public init(
        attachment: EventAttachment,
        data: Data,
        contentType: String? = nil
    ) {
        self.attachment = attachment
        self.data = data
        self.contentType = contentType
    }
}

/// What changed in a calendar since a sync token (RFC 6578).
public enum CalendarChanges: Sendable, Equatable {
    /// The token is too old to say what changed; start again from the calendar's current token.
    case expired
    case changes(token: String, changed: [EventRecord], changedCount: Int, removed: [EventID])
}
