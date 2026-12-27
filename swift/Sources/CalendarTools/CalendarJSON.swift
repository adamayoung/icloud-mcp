import ICloudCalendar
import JSONKit

/// Calendars and events as the tools answer with them: the TypeScript server's names, in its order.
extension CalendarCollection {
    var json: JSON {
        [
            "id": JSON(id),
            "name": JSON(displayName),
            "description": JSON(description),
            "color": JSON(color),
            "timeZone": JSON(timeZone),
            "readOnly": JSON(readOnly),
            "subscribed": JSON(subscription != nil),
        ]
    }
}

extension EventSummary {
    var json: JSONObject {
        [
            "id": JSON(id.rawValue),
            "calendarId": JSON(calendarID),
            "calendarName": JSON(calendarName),
            "uid": JSON(uid),
            "recurrenceId": JSON(recurrenceID),
            "recurring": JSON(recurring),
            "title": JSON(title),
            "start": JSON(time.start),
            "end": JSON(time.end),
            "allDay": JSON(time.allDay),
            "timeZone": JSON(time.timeZone),
            "location": JSON(location),
            "status": JSON(status),
            "myResponse": JSON(myResponse),
        ]
    }
}

extension EventPerson {
    var json: JSONObject { ["name": JSON(name), "email": JSON(email)] }
}

extension EventDetail {
    var json: JSONObject {
        summary.json.merging([
            "description": JSON(description),
            "url": JSON(url),
            "organizer": organizer.map { .object($0.json) } ?? .null,
            "attendees": .array(
                attendees.map {
                    .object($0.person.json.merging(["role": JSON($0.role), "status": JSON($0.status)]))
                }),
            "recurrenceRule": JSON(recurrenceRule),
            "availability": JSON(availability.rawValue),
            "categories": JSON(categories),
            "alarms": .array(
                alarms.map {
                    [
                        "action": JSON($0.action),
                        "minutesBefore": JSON($0.minutesBefore),
                        "relativeTo": JSON($0.relativeTo?.rawValue),
                        "at": JSON($0.at.map(CalendarTime.eventText)),
                    ]
                }),
            "attachments": .array(
                attachments.map {
                    [
                        "index": JSON($0.index),
                        "filename": JSON($0.filename),
                        "mimeType": JSON($0.mimeType),
                        "size": JSON($0.size),
                        "source": JSON($0.source.rawValue),
                        "url": JSON($0.url),
                    ]
                }),
            "created": JSON(created.map(CalendarTime.eventText)),
            "lastModified": JSON(lastModified.map(CalendarTime.eventText)),
        ])
    }
}

extension EventListing {
    /// Malformed events named in a result; the count covers them all.
    private static let maxUnreadableListed = 20

    /// What a result leaves out: calendars and events that could not be read.
    var skippedJSON: JSONObject {
        [
            "unavailableCalendars": unavailableCalendars.isEmpty
                ? nil
                : .array(
                    unavailableCalendars.map {
                        ["calendarId": JSON($0.calendarID), "name": JSON($0.name), "reason": JSON($0.reason)]
                    }),
            "unreadableEvents": unreadableEvents.isEmpty
                ? nil
                : [
                    "count": JSON(unreadableEvents.count),
                    "events": .array(
                        unreadableEvents.prefix(Self.maxUnreadableListed).map {
                            [
                                "calendarId": JSON($0.calendarID), "calendarName": JSON($0.calendarName),
                                "title": JSON($0.title),
                            ]
                        }),
                ],
        ]
    }
}
