public import Foundation
import ICloudCore

/// The iCalendar text a calendar write would save, worked out without touching iCloud.
public enum EventEdits {
    public enum Edit: Sendable, Equatable {
        case create(NewEvent, uid: String, productID: String)
        case update(EventChanges, recurrenceID: String?, current: EventDetail)
        /// Removes one occurrence of a series.
        case cancel(recurrenceID: String)
        case reply(InvitationReply, recurrenceID: String?, me: Set<String>)
    }

    public enum Outcome: Sendable, Equatable {
        /// The resource to save, or nil when nothing would be left of it. `kept` is set for an update.
        case resource(String?, kept: [KeptOccurrence]?)
        /// The change can't be made. The message is safe to show.
        case refused(String)
        /// Something unexpected in the event stopped the edit.
        case failed
    }

    /// Applies `edit` to `ics` (ignored for a create).
    ///
    /// - Parameters:
    ///   - defaultZone: The zone for times when neither the caller nor the event names one.
    ///   - floatingZone: The zone floating recurrence ids were listed in.
    ///   - advice: What a refusal tells the caller to do next.
    public static func apply(
        _ edit: Edit, to ics: String, defaultZone: String, floatingZone: String, now: Date,
        advice: CalendarAdvice = .plain
    ) -> Outcome {
        do {
            switch edit {
            case .create(let event, let uid, let productID):
                let options = EventEditor.CreateOptions(
                    uid: uid, now: now, defaultZone: defaultZone, productID: productID)
                return .resource(try EventEditor.newEvent(EventFields(event), options: options), kept: nil)
            case .update(let changes, let recurrenceID, let current):
                let options = EventEditor.UpdateOptions(
                    recurrenceID: recurrenceID, floatingZone: floatingZone, defaultZone: defaultZone,
                    current: current,
                    now: now)
                let updated = try EventEditor.updated(ics, EventFields(changes), options: options)
                return .resource(updated.ics, kept: updated.keptOccurrences)
            case .cancel(let recurrenceID):
                return .resource(
                    try EventEditor.withoutOccurrence(
                        ics, recurrenceID: recurrenceID, floatingZone: floatingZone, now: now), kept: nil)
            case .reply(let reply, let recurrenceID, let me):
                return .resource(
                    try EventEditor.replied(
                        ics, reply, recurrenceID: recurrenceID, floatingZone: floatingZone, me: me),
                    kept: nil)
            }
        } catch let error as CalendarEditError {
            return .refused(
                error.noSuchOccurrence ? "\(error.message) \(advice.findOccurrence)" : error.message)
        } catch {
            return .failed
        }
    }
}

extension EventFields {
    init(_ event: NewEvent) {
        self.init(
            title: event.title, start: event.start, end: event.end, allDay: event.allDay,
            timeZone: event.timeZone,
            location: event.location.map { .set($0) } ?? .keep,
            description: event.description.map { .set($0) } ?? .keep,
            availability: event.availability, alarmMinutesBefore: event.alarmMinutesBefore,
            recurrenceRule: event.recurrenceRule.map { .set($0) } ?? .keep)
    }

    init(_ changes: EventChanges) {
        self.init(
            title: changes.title, start: changes.start, end: changes.end, allDay: changes.allDay,
            timeZone: changes.timeZone, location: changes.location, description: changes.description,
            availability: changes.availability, alarmMinutesBefore: changes.alarmMinutesBefore,
            recurrenceRule: changes.recurrenceRule)
    }
}
