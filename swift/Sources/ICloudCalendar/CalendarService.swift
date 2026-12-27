public import ICloudCore

/// Reads one account's calendars over CalDAV.
///
/// Sends only PROPFIND and REPORT, plus GET of a managed attachment of one of the user's own
/// events. A subscribed calendar's feed is fetched without credentials from the address iCloud
/// gives, never one from a caller. Errors are ``ICloudError``.
public protocol CalendarReading: Sendable {
    func principal() async throws -> CalendarPrincipal

    func calendars() async throws -> [CalendarCollection]

    /// Every occurrence that overlaps the query's range, recurring events expanded, sorted by start.
    func events(_ query: EventQuery) async throws -> EventListing

    /// One event, or one occurrence of a series when `recurrenceID` is given.
    func event(_ id: EventID, recurrenceID: String?, options: EventReadOptions) async throws -> EventRecord

    /// The bytes of one attachment: inline data, or a file stored in iCloud. A `link` attachment is
    /// never fetched. Refuses anything over `maxBytes`.
    func attachment(
        _ index: Int,
        of id: EventID,
        recurrenceID: String?,
        options: EventReadOptions,
        maxBytes: Int
    ) async throws -> EventAttachmentContent

    /// What changed in one calendar since `syncToken`. At most `limit` changed events are read, but
    /// every change is counted and every removed id is given. Times are in `displayTimeZone`, or in
    /// each event's own zone when it is nil.
    func changes(
        in calendarID: String,
        since syncToken: String,
        limit: Int,
        displayTimeZone: String?
    ) async throws -> CalendarChanges

    /// Checks the CalDAV connection step by step. Never throws: a failure is a failed step.
    func diagnose() async -> DAVDiagnosis
}

/// Changes the user's own events, in two steps: plan, then commit.
///
/// Subscribed and read-only calendars stay read-only. Other people's invitations can only be
/// answered, never edited or deleted. A commit is one PUT or DELETE of a single resource inside
/// the caller's own calendar home, always conditional. No calendar is ever created or deleted.
public protocol CalendarWriting: CalendarReading {
    /// Works out a new event in `calendarID`, or in the default calendar when nil. Changes nothing.
    func planCreate(
        _ event: NewEvent,
        in calendarID: String?,
        options: EventWriteOptions
    ) async throws -> PlannedEventWrite

    /// Works out a change to a series or to one occurrence. Changes nothing.
    func planUpdate(
        _ id: EventID,
        recurrenceID: String?,
        changes: EventChanges,
        options: EventWriteOptions
    ) async throws -> PlannedEventWrite

    /// Works out deleting an event or one occurrence of a series. Changes nothing.
    func planDelete(
        _ id: EventID,
        recurrenceID: String?,
        options: EventWriteOptions
    ) async throws -> PlannedEventWrite

    /// Works out the owner's reply to an invitation. Changes nothing.
    func planReply(
        _ reply: InvitationReply,
        to id: EventID,
        recurrenceID: String?,
        options: EventWriteOptions
    ) async throws -> PlannedEventWrite

    /// Makes a planned write. Throws ``ICloudError/changedSincePreview(_:)`` when the event is no
    /// longer at the plan's version.
    func commit(_ plan: PlannedEventWrite) async throws -> EventWriteResult
}

/// Makes a calendar client for one tool call with that call's credentials. Tests pass a fake.
public protocol CalendarProviding: Sendable {
    func reader(for credentials: AppleCredentials) -> any CalendarReading
    func writer(for credentials: AppleCredentials) -> any CalendarWriting
}
