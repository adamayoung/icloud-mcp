import ContentLineKit
import DAVKit
import Foundation
import ICloudCore

/// Calendar writes: create, update and delete the user's own events, and reply to invitations. A
/// port of the iCloud side of `writeTools.ts`.
///
/// A plan reads and changes nothing. A commit is one PUT or DELETE of a single resource in the
/// caller's own calendar home, conditional on the version the plan read (or on the resource not
/// existing, for a create). Subscribed and read-only calendars are refused.
extension CalDAVCalendar: CalendarWriting {
    private static let messages = DAVWriteMessages(
        changed: "The event changed in iCloud since the preview, so nothing was written. Call the tool "
            + "again without confirmToken for a new preview.",
        exists: "An event with this id already exists in iCloud, so nothing was written. Call the "
            + "tool again without confirmToken for a new preview.",
        checkHint: "Check the event with calendar_get_event before trying again.",
        outsideHome: "Refusing to write outside your own calendars"
    )

    /// The calendar's own zone when it's an IANA name; iCloud can hold Windows names like
    /// "Pacific Standard Time".
    private static func zone(of calendar: CalendarCollection) -> String {
        calendar.timeZone.flatMap { ZoneClock.isValidTimeZone($0) ? $0 : nil } ?? "UTC"
    }

    /// The calendar with this id, if the user can write events to it.
    private func writableCalendar(_ id: String) async throws(ICloudError) -> Located {
        guard let found = try await located().first(where: { $0.calendar.id == id }),
            found.calendar.holdsEvents
        else {
            throw .refused("No calendar with id \(id). Use calendar_list_calendars to find the id.")
        }
        let name = found.calendar.displayName ?? id
        if found.calendar.subscription != nil {
            throw .refused(
                "\(name) is a subscribed calendar, which is read-only here. Change it in the calendar it comes from."
            )
        }
        if found.calendar.readOnly {
            throw .refused("\(name) is read-only for you, so its events can’t be changed.")
        }
        return found
    }

    /// An event (or one occurrence) in a writable calendar, with the ETag to write against.
    private struct Loaded {
        var calendar: CalendarCollection
        var ics: String
        var etag: String
        var detail: EventDetail
        var source: EventSource
        var format: EventFormat
    }

    private func load(_ id: EventID, recurrenceID: String?, floatingZone: String) async throws(ICloudError)
        -> Loaded
    {
        let (calendarID, url) = try CalendarResource.event(id, in: try await dav.home())
        let calendar = try await writableCalendar(calendarID).calendar
        guard let object = try await dav.resource(at: url) else {
            throw .refused(
                "No event with id \(id.rawValue). Use calendar_list_events or calendar_search_events to find ids."
            )
        }
        guard let etag = object.etag else {
            throw .refused("iCloud did not return a version for this event, so it can’t be changed safely")
        }
        let source = EventSource(id: id, calendarID: calendarID, calendarName: calendar.displayName)
        let format = EventFormat(rangeTimeZone: floatingZone)
        guard
            let detail = EventReader.find(
                object.data, source: source, recurrenceID: recurrenceID, format: format)
        else {
            throw .refused(
                recurrenceID.map { "Event \(id.rawValue) has no occurrence \($0)" }
                    ?? "Event \(id.rawValue) has no readable VEVENT")
        }
        return Loaded(
            calendar: calendar, ics: object.data, etag: etag, detail: detail, source: source, format: format)
    }

    private static func lower(_ email: String?) -> String {
        email.map { Values.trim($0).lowercased() } ?? ""
    }

    /// Who sent an event (or one occurrence of it) and who it went to.
    private struct Invitation {
        var organizer: String?
        var attendees: [String]

        init(organizer: String?, attendees: [String]) {
            self.organizer = organizer
            self.attendees = attendees
        }

        init(_ detail: EventDetail) {
            self.init(
                organizer: detail.organizer?.email ?? detail.organizer?.name,
                attendees: detail.attendees.map { CalDAVCalendar.lower($0.person.email) })
        }
    }

    /// Every invitation a change touches: the event's own and, for a whole series, those of the
    /// occurrences changed on their own, which can have guests the series doesn't.
    private static func invitations(in loaded: Loaded, recurrenceID: String?) -> [Invitation] {
        let own = Invitation(loaded.detail)
        if recurrenceID != nil { return [own] }
        let events = CalendarDocument(parsing: loaded.ics)?.events ?? []
        let overrides = events.filter { $0.hasProperty("recurrence-id") }.compactMap {
            vevent -> Invitation? in
            let person = vevent.firstProperty("organizer").map(EventReader.person)
            // Without an organizer anywhere it's nobody's invitation, and iCloud emails nobody.
            guard let organizer = person?.email ?? person?.name ?? own.organizer else { return nil }
            return Invitation(
                organizer: organizer,
                attendees: vevent.properties(named: "attendee").map { lower(EventReader.person($0).email) })
        }
        return [own] + overrides
    }

    /// Who the event belongs to.
    private enum Role {
        /// No attendees.
        case own
        /// The user sent it, and iCloud emails the other attendees about changes.
        case organizer(me: Set<String>, notifies: [String])
        /// Someone else's invitation.
        case invited(me: Set<String>, from: String?)
    }

    private func role(_ touched: [Invitation], myEmails: [String]) async throws(ICloudError) -> Role {
        let invitations = touched.filter { !$0.attendees.isEmpty }
        if invitations.isEmpty { return .own }
        let me = try await ownerEmails(myEmails)
        if let others = invitations.first(where: { !me.contains(Self.lower($0.organizer)) }) {
            return .invited(me: me, from: others.organizer)
        }
        var notifies: [String] = []
        for email in invitations.flatMap(\.attendees) where !email.isEmpty && !me.contains(email) {
            if !notifies.contains(email) { notifies.append(email) }
        }
        return .organizer(me: me, notifies: notifies)
    }

    private static func scope(_ detail: EventDetail, _ recurrenceID: String?) -> PlannedEventWrite.Scope {
        recurrenceID != nil ? .occurrence : detail.summary.recurring ? .series : .event
    }

    private static func invitationRefusal(_ from: String?, _ what: String) -> ICloudError {
        .refused(
            "This is an invitation from \(from ?? "someone else"), so only they can \(what) it. Use "
                + "calendar_respond_to_invitation to accept, decline or reply maybe. If that address is "
                + "yours but not on your iCloud account, pass it in myEmails.")
    }

    private static func view(_ event: EventDetail) -> EventView {
        EventView(
            title: event.summary.title, time: event.summary.time, location: event.summary.location,
            description: event.description, availability: event.availability, alarms: event.alarms,
            recurrenceRule: event.recurrenceRule)
    }

    /// The names of the fields that differ, in the order previews list them.
    private static func changed(_ before: EventView, _ after: EventView) -> [String] {
        var names: [String] = []
        func note(_ name: String, _ differs: Bool) {
            if differs { names.append(name) }
        }
        note("title", before.title != after.title)
        note("start", before.time.start != after.time.start)
        note("end", before.time.end != after.time.end)
        note("allDay", before.time.allDay != after.time.allDay)
        note("timeZone", before.time.timeZone != after.time.timeZone)
        note("location", before.location != after.location)
        note("description", before.description != after.description)
        note("availability", before.availability != after.availability)
        note("alarms", before.alarms != after.alarms)
        note("recurrenceRule", before.recurrenceRule != after.recurrenceRule)
        return names
    }

    private func edit(
        _ edit: EventEdits.Edit, _ ics: String, defaultZone: String, floatingZone: String
    ) throws(ICloudError) -> (ics: String?, kept: [KeptOccurrence]) {
        switch EventEdits.apply(
            edit, to: ics, defaultZone: defaultZone, floatingZone: floatingZone, now: clock())
        {
        case .resource(let ics, let kept): return (ics, kept ?? [])
        case .refused(let message): throw .refused(message)
        case .failed: throw .unavailable(ICloudError.Upstream(status: nil, code: "calendar-edit-failed"))
        }
    }

    // MARK: Plans

    func planCreate(
        _ event: NewEvent, in calendarID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        guard let calendarID else {
            throw ICloudError.refused("Pass calendarId from calendar_list_calendars.")
        }
        let calendar = try await writableCalendar(calendarID).calendar
        let uid = newUID()
        let defaultZone = event.timeZone ?? options.defaultTimeZone ?? Self.zone(of: calendar)
        let ics = try edit(
            .create(event, uid: uid, productID: productID), "", defaultZone: defaultZone, floatingZone: "UTC"
        ).ics
        let id = EventID(rawValue: "\(calendarID)/\(uid).ics")
        let source = EventSource(id: id, calendarID: calendarID, calendarName: calendar.displayName)
        guard let ics,
            let made = EventReader.find(ics, source: source, recurrenceID: nil, format: EventFormat())
        else { throw ICloudError.refused("Could not build the event") }
        return PlannedEventWrite(
            kind: .create, id: id, calendarID: calendarID, calendarName: calendar.displayName,
            scope: made.summary.recurring ? .series : .event, after: Self.view(made), iCalendar: ics)
    }

    func planUpdate(
        _ id: EventID, recurrenceID: String?, changes: EventChanges, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        let floatingZone = options.listedTimeZone ?? "UTC"
        let loaded = try await load(id, recurrenceID: recurrenceID, floatingZone: floatingZone)
        let role = try await role(
            Self.invitations(in: loaded, recurrenceID: recurrenceID), myEmails: options.myEmails)
        var notifies: [String] = []
        switch role {
        case .invited(_, let from): throw Self.invitationRefusal(from, "change")
        case .organizer(_, let addresses): notifies = addresses
        case .own: break
        }
        let (ics, kept) = try edit(
            .update(changes, recurrenceID: recurrenceID, current: loaded.detail), loaded.ics,
            defaultZone: options.defaultTimeZone ?? Self.zone(of: loaded.calendar), floatingZone: floatingZone
        )
        let before = Self.view(loaded.detail)
        guard let ics,
            let after = EventReader.find(
                ics, source: loaded.source, recurrenceID: recurrenceID, format: loaded.format)
        else { throw ICloudError.refused("The change would leave the event unreadable") }
        let changed = Self.changed(before, Self.view(after))
        if changed.isEmpty { throw ICloudError.refused("That would not change anything.") }
        return PlannedEventWrite(
            kind: .update, id: id, calendarID: loaded.calendar.id, calendarName: loaded.calendar.displayName,
            scope: Self.scope(loaded.detail, recurrenceID), recurrenceID: recurrenceID, version: loaded.etag,
            before: before, after: Self.view(after), changed: changed, notifies: notifies,
            keptOccurrences: kept,
            iCalendar: ics)
    }

    func planDelete(
        _ id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        let floatingZone = options.listedTimeZone ?? "UTC"
        let loaded = try await load(id, recurrenceID: recurrenceID, floatingZone: floatingZone)
        let role = try await role(
            Self.invitations(in: loaded, recurrenceID: recurrenceID), myEmails: options.myEmails)
        var notifies: [String] = []
        switch role {
        case .invited(_, let from): throw Self.invitationRefusal(from, "delete")
        case .organizer(_, let addresses): notifies = addresses
        case .own: break
        }
        var ics: String?
        if let recurrenceID {
            ics = try edit(
                .cancel(recurrenceID: recurrenceID), loaded.ics, defaultZone: "UTC",
                floatingZone: floatingZone
            )
            .ics
        }
        return PlannedEventWrite(
            kind: .delete, id: id, calendarID: loaded.calendar.id, calendarName: loaded.calendar.displayName,
            scope: Self.scope(loaded.detail, recurrenceID), recurrenceID: recurrenceID, version: loaded.etag,
            before: Self.view(loaded.detail), notifies: notifies, iCalendar: ics)
    }

    func planReply(
        _ reply: InvitationReply, to id: EventID, recurrenceID: String?, options: EventWriteOptions
    ) async throws -> PlannedEventWrite {
        let floatingZone = options.listedTimeZone ?? "UTC"
        let loaded = try await load(id, recurrenceID: recurrenceID, floatingZone: floatingZone)
        let me: Set<String>
        switch try await role([Invitation(loaded.detail)], myEmails: options.myEmails) {
        case .own: throw ICloudError.refused("This event has no attendees, so there is nothing to reply to.")
        case .organizer:
            throw ICloudError.refused("You organized this event, so there is nothing to reply to.")
        case .invited(let addresses, _): me = addresses
        }
        let mine = loaded.detail.attendees.first { me.contains(Self.lower($0.person.email)) }
        let current = mine.map { $0.status ?? "needs-action" }
        if current == reply.rawValue { throw ICloudError.refused("Your reply is already \(reply.rawValue).") }
        let ics = try edit(
            .reply(reply, recurrenceID: recurrenceID, me: me), loaded.ics, defaultZone: "UTC",
            floatingZone: floatingZone
        ).ics
        return PlannedEventWrite(
            kind: .reply, id: id, calendarID: loaded.calendar.id, calendarName: loaded.calendar.displayName,
            scope: Self.scope(loaded.detail, recurrenceID), recurrenceID: recurrenceID, version: loaded.etag,
            before: Self.view(loaded.detail), changed: ["myResponse"], organizer: loaded.detail.organizer,
            replyFrom: current, reply: reply, iCalendar: ics)
    }

    // MARK: Commit

    func commit(_ plan: PlannedEventWrite) async throws -> EventWriteResult {
        let url = try CalendarResource.event(plan.id, in: try await dav.home()).url
        switch plan.kind {
        case .create:
            guard let ics = plan.iCalendar else { throw ICloudError.refused("Nothing to create") }
            do {
                let etag = try await dav.put(
                    url, body: ics, precondition: .create, depth: 2, messages: Self.messages)
                return EventWriteResult(id: plan.id, version: etag)
            } catch ICloudError.unconfirmedWrite(let message) {
                // A retry gets a new UID, so iCloud can't tell it's the same event.
                throw ICloudError.unconfirmedWrite(
                    "\(message) If it was saved, its id is \(plan.id.rawValue), and creating it again "
                        + "would add a second copy.")
            }
        case .update, .reply, .delete:
            guard let etag = plan.version else { throw ICloudError.refused("Nothing to change") }
            guard let ics = plan.iCalendar else {
                guard plan.kind == .delete else { throw ICloudError.refused("Nothing to change") }
                try await dav.delete(url, etag: etag, depth: 2, messages: Self.messages)
                return EventWriteResult(id: plan.id)
            }
            let saved = try await dav.put(
                url, body: ics, precondition: .etag(etag), depth: 2, messages: Self.messages)
            return EventWriteResult(id: plan.id, version: saved)
        }
    }
}
