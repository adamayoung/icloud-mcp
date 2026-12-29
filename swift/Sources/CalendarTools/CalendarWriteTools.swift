import ICloudCalendar
import ICloudCore
import JSONKit
import MCPToolKit

/// The calendar write tools: create, update and delete the user's own events, and reply to
/// invitations. Each answers through `confirm`: the first call returns a preview and changes
/// nothing; the PUT or DELETE happens only on the confirmed second call, conditional on the version
/// the preview read. Subscribed and read-only calendars are refused.
extension CalendarTools {
    private typealias Args = CalendarParameters

    var createEvent: ToolDefinition {
        .write(
            "calendar_create_event",
            title: "Create event",
            description: "Create an event in one of your own iCloud calendars (not a subscribed or read-only "
                + "one). Without attendees: nobody is invited or emailed. Called without confirmToken it "
                + "only returns a preview of the event and a confirmToken; call again with the same "
                + "arguments plus the token, once the user agrees, to create it. A date-only start "
                + "(2026-12-03) makes an all-day event.",
            parameters: [
                Args.calendarID, Args.newTitle, Args.newStart, Args.newEnd, Args.newAllDay, Args.newTimeZone,
                Args.newLocation, Args.newDescription, Args.newAvailability, Args.alarms, Args.newRule,
            ]
        ) { arguments, context in
            let calendarID = try arguments[Args.calendarID]
            let event = NewEvent(
                title: try arguments[Args.newTitle], start: try arguments[Args.newStart],
                end: try arguments[Args.newEnd], allDay: try arguments[Args.newAllDay],
                timeZone: try arguments[Args.newTimeZone], location: try arguments[Args.newLocation],
                description: try arguments[Args.newDescription],
                availability: try arguments[Args.newAvailability].flatMap {
                    EventAvailability(rawValue: $0.rawValue)
                },
                alarmMinutesBefore: try arguments[Args.alarms], recurrenceRule: try arguments[Args.newRule])
            let writer = calendar.writer(for: context.credentials)
            return try await context.confirm(
                plan: { try await writer.planCreate(event, in: calendarID, options: EventWriteOptions()) },
                preview: { plan in
                    [
                        "action": "create", "calendar": Self.label(plan),
                        "event": .object(Self.view(plan.after)),
                    ]
                },
                commit: { plan in
                    let saved = try await writer.commit(plan)
                    let created: JSONObject = ["id": JSON(saved.id.rawValue)]
                    return ["created": .object(created.merging(Self.view(plan.after)))]
                },
                audit: { plan, result in
                    [
                        "calendarId": JSON(plan.calendarID), "title": JSON(plan.after?.title),
                        "start": JSON(plan.after?.time.start),
                        "eventId": result == nil ? nil : JSON(plan.id.rawValue),
                    ]
                }
            )
        }
    }

    var updateEvent: ToolDefinition {
        .write(
            "calendar_update_event",
            title: "Update event",
            description: "Change an event in one of your own iCloud calendars: title, times, time zone, "
                + "location, notes, busy/free, alerts or repeat rule. Only the fields you pass change; "
                + "pass null to clear location, description or recurrenceRule. With recurrenceId only "
                + "that occurrence changes; without it, the whole series. Invitations from other people "
                + "can’t be changed (reply with calendar_respond_to_invitation). If you organized it with "
                + "attendees, iCloud emails them the change; the preview lists them under notifies. "
                + "Called without confirmToken it only returns a preview; call again with the same "
                + "arguments plus the token, once the user agrees, to apply it.",
            destructive: true,
            parameters: [
                Args.writeEventID, Args.writeRecurrenceID, Args.title, Args.changedStart, Args.changedEnd,
                Args.allDay,
                Args.movedTimeZone, Args.listedTimeZone, Args.location, Args.description, Args.availability,
                Args.alarms, Args.rule, Args.organizerEmails,
            ]
        ) { arguments, context in
            let id = EventID(rawValue: try arguments[Args.writeEventID])
            let recurrenceID = try arguments[Args.writeRecurrenceID]
            let changes = EventChanges(
                title: try arguments[Args.title], start: try arguments[Args.changedStart],
                end: try arguments[Args.changedEnd], allDay: try arguments[Args.allDay],
                timeZone: try arguments[Args.movedTimeZone], location: try arguments[Args.location],
                description: try arguments[Args.description],
                availability: try arguments[Args.availability].flatMap {
                    EventAvailability(rawValue: $0.rawValue)
                },
                alarmMinutesBefore: try arguments[Args.alarms], recurrenceRule: try arguments[Args.rule])
            guard changes != EventChanges() else {
                throw ToolError("Nothing to change: pass at least one field to update.")
            }
            let options = EventWriteOptions(
                listedTimeZone: try arguments[Args.listedTimeZone],
                myEmails: try arguments[Args.organizerEmails] ?? [])
            let writer = calendar.writer(for: context.credentials)
            return try await context.confirm(
                plan: {
                    try await writer.planUpdate(
                        id, recurrenceID: recurrenceID, changes: changes, options: options)
                },
                preview: { plan in
                    let rest: JSONObject = [
                        "changes": Self.changes(plan), "event": .object(Self.view(plan.after)),
                        "occurrencesKeepingTheirOwn": Self.kept(plan), "notifies": Self.notifies(plan),
                        "version": JSON(plan.version),
                    ]
                    return Self.target(plan, action: "update").merging(rest)
                },
                commit: { plan in
                    _ = try await writer.commit(plan)
                    let updated: JSONObject = [
                        "id": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                    ]
                    return ["updated": .object(updated.merging(Self.view(plan.after)))]
                },
                // Which fields changed, never their values (notes can hold anything).
                audit: { plan, _ in
                    [
                        "eventId": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                        "title": JSON(plan.after?.title), "fields": JSON(plan.changed.joined(separator: ",")),
                        "notified": JSON(plan.notifies.count),
                    ]
                }
            )
        }
    }

    var deleteEvent: ToolDefinition {
        .write(
            "calendar_delete_event",
            title: "Delete event",
            description: "Delete an event from one of your own iCloud calendars. With recurrenceId only that "
                + "occurrence is removed; without it, the whole series. Invitations from other people "
                + "can’t be deleted here: decline them with calendar_respond_to_invitation. If you "
                + "organized it with attendees, iCloud emails them a cancellation; the preview lists "
                + "them under notifies. Called without confirmToken it only returns a preview; call again "
                + "with the same arguments plus the token, once the user agrees, to delete it.",
            destructive: true,
            parameters: [Args.writeEventID, Args.writeRecurrenceID, Args.listedZone, Args.organizerEmails]
        ) { arguments, context in
            let id = EventID(rawValue: try arguments[Args.writeEventID])
            let recurrenceID = try arguments[Args.writeRecurrenceID]
            let options = EventWriteOptions(
                listedTimeZone: try arguments[Args.listedZone],
                myEmails: try arguments[Args.organizerEmails] ?? [])
            let writer = calendar.writer(for: context.credentials)
            return try await context.confirm(
                plan: { try await writer.planDelete(id, recurrenceID: recurrenceID, options: options) },
                preview: { plan in
                    Self.target(plan, action: "delete").merging([
                        "event": .object(Self.view(plan.before)), "notifies": Self.notifies(plan),
                        "version": JSON(plan.version),
                    ])
                },
                commit: { plan in
                    _ = try await writer.commit(plan)
                    return [
                        "deleted": [
                            "id": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                            "scope": JSON(plan.scope.rawValue), "title": JSON(plan.before?.title),
                        ]
                    ]
                },
                audit: { plan, _ in
                    [
                        "eventId": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                        "scope": JSON(plan.scope.rawValue), "title": JSON(plan.before?.title),
                        "notified": JSON(plan.notifies.count),
                    ]
                }
            )
        }
    }

    var respondToInvitation: ToolDefinition {
        .write(
            "calendar_respond_to_invitation",
            title: "Reply to invitation",
            description:
                "Accept, decline or reply maybe (tentative) to an invitation in your iCloud calendar. "
                + "iCloud sends your reply to the organizer. With recurrenceId only that occurrence; "
                + "without it, the whole series. Called without confirmToken it only returns a preview; "
                + "call again with the same arguments plus the token, once the user agrees, to reply. "
                + "Invitations in subscribed calendars (e.g. a work Google Calendar) can’t be answered "
                + "here: reply in that calendar.",
            parameters: [
                Args.writeEventID, Args.writeRecurrenceID, Args.response, Args.invitedEmails, Args.listedZone,
            ]
        ) { arguments, context in
            let id = EventID(rawValue: try arguments[Args.writeEventID])
            let recurrenceID = try arguments[Args.writeRecurrenceID]
            let response = try arguments[Args.response]
            guard let reply = InvitationReply(rawValue: response.rawValue) else {
                throw ToolError("response must be accepted, tentative or declined")
            }
            let options = EventWriteOptions(
                listedTimeZone: try arguments[Args.listedZone],
                myEmails: try arguments[Args.invitedEmails] ?? [])
            let writer = calendar.writer(for: context.credentials)
            return try await context.confirm(
                plan: {
                    try await writer.planReply(reply, to: id, recurrenceID: recurrenceID, options: options)
                },
                preview: { plan in
                    Self.target(plan, action: "reply").merging([
                        "event": [
                            "title": JSON(plan.before?.title), "start": JSON(plan.before?.time.start),
                            "end": JSON(plan.before?.time.end),
                            "organizer": plan.organizer.map { .object($0.json) } ?? .null,
                        ],
                        "from": JSON(plan.replyFrom), "to": JSON(plan.reply?.rawValue),
                        "note": "iCloud sends your reply to the organizer.", "version": JSON(plan.version),
                    ])
                },
                commit: { plan in
                    _ = try await writer.commit(plan)
                    return [
                        "replied": [
                            "id": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                            "response": JSON(reply.rawValue), "title": JSON(plan.before?.title),
                        ]
                    ]
                },
                audit: { plan, _ in
                    [
                        "eventId": JSON(plan.id.rawValue), "recurrenceId": JSON(plan.recurrenceID),
                        "scope": JSON(plan.scope.rawValue), "title": JSON(plan.before?.title),
                        "response": JSON(plan.reply?.rawValue),
                    ]
                }
            )
        }
    }

    // MARK: Preview parts

    private static func label(_ plan: PlannedEventWrite) -> JSON {
        ["id": JSON(plan.calendarID), "name": JSON(plan.calendarName)]
    }

    private static func view(_ view: EventView?) -> JSONObject { view?.json ?? [:] }

    /// What every preview of a change to an existing event starts with.
    private static func target(_ plan: PlannedEventWrite, action: String) -> JSONObject {
        [
            "action": JSON(action), "calendar": label(plan), "eventId": JSON(plan.id.rawValue),
            "recurrenceId": JSON(plan.recurrenceID), "scope": JSON(plan.scope.rawValue),
        ]
    }

    /// `{ field: { from, to } }` for every field that differs.
    private static func changes(_ plan: PlannedEventWrite) -> JSON {
        var changed: JSONObject = [:]
        for field in plan.changed {
            let from: JSON = plan.before?.json(field) ?? .null
            let to: JSON = plan.after?.json(field) ?? .null
            let pair: JSONObject = ["from": from, "to": to]
            changed[field] = .object(pair)
        }
        return .object(changed)
    }

    /// The occurrences that keep their own values. Left out when there are none.
    private static func kept(_ plan: PlannedEventWrite) -> JSON? {
        if plan.keptOccurrences.isEmpty { return nil }
        let occurrences = plan.keptOccurrences.map { item -> JSON in
            let entry: JSONObject = ["recurrenceId": JSON(item.recurrenceID), "keeps": JSON(item.keeps)]
            return .object(entry)
        }
        let note =
            "These occurrences were changed on their own before, so they keep their own value for these fields."
        let object: JSONObject = ["occurrences": .array(occurrences), "note": JSON(note)]
        return .object(object)
    }

    /// Who iCloud emails about the change. Left out when it emails nobody.
    private static func notifies(_ plan: PlannedEventWrite) -> JSON? {
        plan.notifies.isEmpty
            ? nil
            : [
                "attendees": JSON(plan.notifies),
                "note": "You organized this event, so iCloud emails these attendees about the change.",
            ]
    }
}
