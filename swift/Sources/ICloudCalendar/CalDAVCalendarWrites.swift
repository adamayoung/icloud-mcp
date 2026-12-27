import ICloudCore

/// Calendar writes are not ported yet: every plan is refused, so nothing can be committed.
extension CalDAVCalendar: CalendarWriting {
    private static let notYet = ICloudError.refused("Calendar changes are not available in this server yet.")

    func planCreate(
        _ event: NewEvent, in calendarID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite { throw Self.notYet }

    func planUpdate(
        _ id: EventID, recurrenceID: String?, changes: EventChanges, options: EventWriteOptions
    ) async throws -> PlannedEventWrite { throw Self.notYet }

    func planDelete(
        _ id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite { throw Self.notYet }

    func planReply(
        _ reply: InvitationReply, to id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite { throw Self.notYet }

    func commit(_ plan: PlannedEventWrite) async throws -> EventWriteResult { throw Self.notYet }
}
