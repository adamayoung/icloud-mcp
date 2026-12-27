// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Ported from ical.js 2.2.1 (https://github.com/kewisch/ical.js).
// Portions Copyright (C) Philipp Kewisch

/// Which types properties and parameters have in one format: ical.js's "design set".
struct DesignSet: Sendable {
    enum Format: Sendable { case iCalendar, vCard4, vCard3 }

    struct Property: Sendable {
        var defaultType: String
        /// Values are separated by commas.
        var isMultiValue = false
        /// The value has parts separated by semicolons.
        var isStructured = false
        var detection = Detection.none
    }

    /// How a property's type is read from its value when that wins over VALUE=.
    enum Detection: Sendable {
        case none, dateOrDateTime, dateOrDateTimeOrPeriod

        func type(of value: UTF16Text) -> String? {
            switch self {
            case .none: nil
            case .dateOrDateTimeOrPeriod where value.contains("/"): "period"
            case .dateOrDateTime, .dateOrDateTimeOrPeriod:
                value.contains("T") ? "date-time" : "date"
            }
        }
    }

    struct Parameter: Sendable {
        var type: String
        var isMultiValue = false
        /// Each of several values gets its own double quotes.
        var quotesEachValue = false
    }

    let format: Format
    let properties: [String: Property]
    let parameters: [String: Parameter]

    /// Whether property names can carry an `item1.` group.
    var hasGroups: Bool { format != .iCalendar }

    static func forComponent(named name: String) -> DesignSet {
        switch name {
        case "vcard": vCard4
        case "vcard3": vCard3
        default: iCalendar
        }
    }

    private static let common: [String: Property] = [
        "categories": Property(defaultType: "text", isMultiValue: true),
        "url": Property(defaultType: "uri"),
        "version": Property(defaultType: "text"),
        "uid": Property(defaultType: "text"),
    ]

    private static func properties(
        _ types: [String: [String]], _ special: [String: Property]
    ) -> [String: Property] {
        var all = common
        for (type, names) in types {
            for name in names { all[name] = Property(defaultType: type) }
        }
        return all.merging(special) { $1 }
    }

    static let iCalendar = DesignSet(
        format: .iCalendar,
        properties: properties(
            [
                "text": [
                    "action", "calscale", "class", "comment", "contact", "description", "location",
                    "method", "prodid", "related-to", "status", "summary", "transp", "tzid",
                    "tzname",
                ],
                "uri": ["attach", "tzurl"],
                "cal-address": ["attendee", "organizer"],
                "date-time": [
                    "completed", "created", "dtend", "dtstamp", "dtstart", "due", "last-modified",
                    "recurrence-id",
                ],
                "duration": ["duration", "trigger"],
                "recur": ["exrule", "rrule"],
                "integer": ["percent-complete", "priority", "repeat", "sequence"],
                "utc-offset": ["tzoffsetfrom", "tzoffsetto"],
            ],
            [
                "exdate": Property(defaultType: "date-time", isMultiValue: true),
                "rdate": Property(
                    defaultType: "date-time", isMultiValue: true,
                    detection: .dateOrDateTimeOrPeriod),
                "freebusy": Property(defaultType: "period", isMultiValue: true),
                "geo": Property(defaultType: "float", isStructured: true),
                "resources": Property(defaultType: "text", isMultiValue: true),
                "request-status": Property(defaultType: "text", isStructured: true),
            ]),
        parameters: [
            "delegated-from": Parameter(
                type: "cal-address", isMultiValue: true, quotesEachValue: true),
            "delegated-to": Parameter(
                type: "cal-address", isMultiValue: true, quotesEachValue: true),
            "member": Parameter(type: "cal-address", isMultiValue: true, quotesEachValue: true),
            "sent-by": Parameter(type: "cal-address"),
        ])

    static let vCard4 = DesignSet(
        format: .vCard4,
        properties: properties(
            [
                "text": ["email", "fn", "kind", "note", "role", "title", "tz", "xml"],
                "uri": [
                    "caladruri", "caluri", "fburl", "geo", "impp", "key", "logo", "member",
                    "photo", "related", "sound", "source", "tel",
                ],
                "date-and-or-time": ["anniversary", "bday"],
                "language-tag": ["lang"],
                "timestamp": ["rev"],
            ],
            [
                "adr": Property(defaultType: "text", isMultiValue: true, isStructured: true),
                "n": Property(defaultType: "text", isMultiValue: true, isStructured: true),
                "org": Property(defaultType: "text", isStructured: true),
                "clientpidmap": Property(defaultType: "text", isStructured: true),
                "gender": Property(defaultType: "text", isStructured: true),
                "nickname": Property(defaultType: "text", isMultiValue: true),
            ]),
        parameters: ["type": Parameter(type: "text", isMultiValue: true)])

    static let vCard3 = DesignSet(
        format: .vCard3,
        properties: properties(
            [
                "text": [
                    "class", "email", "fn", "label", "mailer", "prodid", "role", "sort-string",
                    "title",
                ],
                "binary": ["key", "logo", "photo", "sound"],
                "phone-number": ["tel"],
                "utc-offset": ["tz"],
                "vcard": ["agent"],
            ],
            [
                "adr": Property(defaultType: "text", isMultiValue: true, isStructured: true),
                "n": Property(defaultType: "text", isMultiValue: true, isStructured: true),
                "org": Property(defaultType: "text", isStructured: true),
                "geo": Property(defaultType: "float", isStructured: true),
                "nickname": Property(defaultType: "text", isMultiValue: true),
                "note": Property(defaultType: "text", isMultiValue: true),
                "bday": Property(defaultType: "date-time", detection: .dateOrDateTime),
                "rev": Property(defaultType: "date-time", detection: .dateOrDateTime),
            ]),
        parameters: ["type": Parameter(type: "text", isMultiValue: true)])
}
