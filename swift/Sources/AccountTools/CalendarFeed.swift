import Foundation
import ICloudCalendar
import JSONKit

/// Events added, changed and removed per calendar since a cursor.
struct CalendarFeed: Sendable {
    struct Calendar: Sendable {
        var id: String
        var name: String?
        var state: TrackState
        // Only filled in when the state is `ok`.
        var changed: [Event] = []
        var changedCount = 0
        var removed: [EventID] = []
        var removedCount = 0
    }

    struct Event: Sendable {
        var event: EventDetail
        /// Created after the cursor was issued, rather than changed.
        var added: Bool
    }

    let limit: Int
    var calendars: [Calendar] = []
    /// Ids in the cursor that iCloud no longer lists.
    var removedCalendars: [String] = []
    /// The calendars' sync tokens, for the next cursor.
    var next: [String: String] = [:]

    init(
        since cursor: ChangeCursor?, limit: Int, timeZone: String?, _ reader: any CalendarReading
    ) async throws {
        self.limit = limit
        let collections = try await reader.calendars().filter(\.holdsEvents)
        for collection in collections {
            var calendar = Calendar(id: collection.id, name: collection.displayName, state: .ok)
            if let token = collection.syncToken {
                next[collection.id] = token
                if let before = cursor?.calendars?[collection.id], let cursor {
                    if before != token {
                        let changes = try await reader.changes(
                            in: collection.id, since: before, limit: limit, displayTimeZone: timeZone)
                        next[collection.id] = calendar.apply(changes, since: cursor, limit: limit) ?? token
                    }
                } else {
                    calendar.state = .baseline
                }
            } else {
                calendar.state = .untracked
            }
            calendars.append(calendar)
        }
        let current = Set(collections.map(\.id))
        removedCalendars = (cursor?.calendars ?? [:]).keys.filter { !current.contains($0) }.sorted()
    }

    var json: JSON {
        [
            "changedCount": JSON(calendars.reduce(0) { $0 + $1.changedCount }),
            "removedCount": JSON(calendars.reduce(0) { $0 + $1.removedCount }),
            "calendars": .array(calendars.map { $0.json(limit: limit) }),
            "removedCalendars": JSON(removedCalendars),
        ]
    }
}

extension CalendarFeed.Calendar {
    /// Records what changed. Returns the token to go on from, or nil when the old one had expired.
    fileprivate mutating func apply(
        _ changes: CalendarChanges, since cursor: ChangeCursor, limit: Int
    ) -> String? {
        switch changes {
        case .expired:
            state = .reset
            return nil
        case .changes(let token, let changed, let changedCount, let removed):
            self.changed = changed.map { record in
                let created = record.event.created
                return .init(event: record.event, added: created.map { $0 >= cursor.issuedAt } ?? false)
            }
            self.changedCount = changedCount
            self.removed = Array(removed.prefix(limit))
            removedCount = removed.count
            return token
        }
    }

    /// `limit` cuts both lists. An event that could not be read is missing without being cut.
    fileprivate func json(limit: Int) -> JSON {
        [
            "calendarId": JSON(id),
            "name": JSON(name),
            "state": JSON(state),
            "changedCount": JSON(changedCount),
            "removedCount": JSON(removedCount),
            "changed": .array(changed.map(\.json)),
            "removed": JSON(removed.map(\.rawValue)),
            "truncated": JSON(changedCount > limit || removedCount > limit),
        ]
    }
}

extension CalendarFeed.Event {
    fileprivate var json: JSON {
        let summary = event.summary
        return [
            "id": JSON(summary.id.rawValue),
            "change": added ? "added" : "updated",
            "title": JSON(summary.title),
            "start": JSON(summary.time.start),
            "end": JSON(summary.time.end),
            "allDay": JSON(summary.time.allDay),
            "recurring": JSON(summary.recurring),
            "lastModified": JSON(event.lastModified?.formatted(.iso8601)),
        ]
    }
}
