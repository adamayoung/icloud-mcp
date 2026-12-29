/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/time.js and lib/ical/design.js (value parsing).

/// A DATE or DATE-TIME value: wall-clock fields plus the zone they are read in.
///
/// The fields read back normalised: a 13th month, a 32nd day or a 25th hour has been folded into
/// the larger units, the way `ICAL.Time` reads back. The value also remembers the fields as they
/// were written, because ical.js starts a rule from the written fields of DTSTART and only then
/// normalises them, so `20261340T250000` repeats differently from the date it normalises to.
/// Two values are equal when they were written the same way in the same zone.
public struct ICalTime: Sendable, Hashable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int
    public let hour: Int
    public let minute: Int
    public let second: Int
    /// True for a DATE value. Its time of day is always midnight.
    public let isDate: Bool
    public let zone: ICalZone
    /// The fields as written, before normalisation.
    let written: WorkingTime.Fields

    /// A snapshot of a working time, whose fields are read (and so normalised) here.
    init(_ time: WorkingTime) {
        year = time.year
        month = time.month
        day = time.day
        hour = time.hour
        minute = time.minute
        second = time.second
        isDate = time.isDate
        zone = time.zone
        var fields = WorkingTime.Fields()
        fields.year = year
        fields.month = month
        fields.day = day
        fields.hour = hour
        fields.minute = minute
        fields.second = second
        fields.isDate = isDate
        written = fields
    }

    /// `new ICAL.Time({ ... }, zone)`: keeps the fields as given and reads them back normalised.
    init(written fields: WorkingTime.Fields, zone: ICalZone) {
        let time = WorkingTime(written: fields, zone: zone)
        // A date is normalised as soon as ical.js builds it; a date-time keeps what was written.
        written = fields.isDate ? time.rawFields : fields
        year = time.year
        month = time.month
        day = time.day
        hour = time.hour
        minute = time.minute
        second = time.second
        isDate = time.isDate
        self.zone = zone
    }

    /// A date-time. Out-of-range fields overflow into the larger units.
    public init(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
        zone: ICalZone = .floating
    ) {
        var fields = WorkingTime.Fields()
        fields.year = year
        fields.month = month
        fields.day = day
        fields.hour = hour
        fields.minute = minute
        fields.second = second
        self.init(written: fields, zone: zone)
    }

    /// A date.
    public init(year: Int, month: Int, day: Int) {
        var fields = WorkingTime.Fields()
        fields.year = year
        fields.month = month
        fields.day = day
        fields.isDate = true
        self.init(written: fields, zone: .floating)
    }

    /// Parses a DATE or DATE-TIME value in iCalendar form (`20261203`, `20261203T090000`,
    /// `20261203T090000Z`), accepting and rejecting what ical.js does in its default lenient mode.
    ///
    /// - Parameters:
    ///   - text: The value as written in the file.
    ///   - type: The property's value type, `date` or `date-time`. In lenient mode ical.js lets
    ///     either hold the other, so it only matters for malformed text.
    ///   - zone: The zone for a value without `Z`: what the TZID parameter resolves to (see
    ///     `ICalZone.resolve`). A value ending in `Z` is UTC whatever this says. Ignored for dates.
    public init(icalendar text: String, type: ValueType = .dateTime, zone: ICalZone = .floating)
        throws
    {
        let jcal: String
        switch type {
        case .date: jcal = ICalTime.dateFromICAL(text)
        case .dateTime: jcal = ICalTime.dateTimeFromICAL(text)
        }
        self = try ICalTime(jcal: jcal, zone: zone)
    }

    public enum ValueType: Sendable {
        case date
        case dateTime
    }

    /// Parses the form ical.js prints and keeps in jCal (`2026-12-03`, `2026-12-03T09:00:00`,
    /// `2026-12-03T09:00:00Z`), as `ICAL.Time.fromString` does.
    public init(jcal aValue: String, zone: ICalZone = .floating) throws {
        let chars = Array(aValue.utf16)
        func slice(_ from: Int, _ to: Int) -> String {
            let lower = min(from, chars.count)
            let upper = min(to, chars.count)
            return String(decoding: chars[lower..<max(lower, upper)], as: UTF16.self)
        }
        if chars.count > 10 {
            if chars.count < 19 {
                throw ICalRecurrenceError.invalidValue("invalid date-time value: \"\(aValue)\"")
            }
            let isUTC = chars.last == 0x5A
            self.init(
                year: try strictParseInt(slice(0, 4)),
                month: try strictParseInt(slice(5, 7)),
                day: try strictParseInt(slice(8, 10)),
                hour: try strictParseInt(slice(11, 13)),
                minute: try strictParseInt(slice(14, 16)),
                second: try strictParseInt(slice(17, 19)),
                zone: isUTC ? .utc : zone)
        } else {
            self.init(
                year: try strictParseInt(slice(0, 4)),
                month: try strictParseInt(slice(5, 7)),
                day: try strictParseInt(slice(8, 10)))
        }
    }

    /// `design.icalendar.value.date.fromICAL`.
    static func dateFromICAL(_ aValue: String) -> String {
        let chars = Array(aValue.utf16)
        if chars.count >= 15 {
            return dateTimeFromICAL(aValue)
        }
        return slice(chars, 0, 4) + "-" + slice(chars, 4, 6) + "-" + slice(chars, 6, 8)
    }

    /// `design.icalendar.value['date-time'].fromICAL`.
    static func dateTimeFromICAL(_ aValue: String) -> String {
        let chars = Array(aValue.utf16)
        if chars.count == 8 {
            return dateFromICAL(aValue)
        }
        var result =
            slice(chars, 0, 4) + "-" + slice(chars, 4, 6) + "-" + slice(chars, 6, 8) + "T"
            + slice(chars, 9, 11) + ":" + slice(chars, 11, 13) + ":" + slice(chars, 13, 15)
        if chars.count > 15 && chars[15] == 0x5A {
            result += "Z"
        }
        return result
    }

    private static func slice(_ chars: [UInt16], _ from: Int, _ to: Int) -> String {
        let lower = min(from, chars.count)
        let upper = min(to, chars.count)
        return String(decoding: chars[lower..<max(lower, upper)], as: UTF16.self)
    }

    /// `2026-12-03` for a date, `2026-12-03T09:00:00` for a date-time, with `Z` when it is UTC.
    /// This is `ICAL.Time#toString()`, which ical.js also uses as the key of an override.
    public var description: String {
        WorkingTime(self).toString()
    }

    /// The value in iCalendar form, e.g. `20261203T090000Z`.
    public var icalendarText: String {
        var result = "\(year)\(pad2(month))\(pad2(day))"
        if !isDate {
            result += "T\(pad2(hour))\(pad2(minute))\(pad2(second))"
            if zone == .utc { result += "Z" }
        }
        return result
    }

    /// Seconds since 1970 of this time read in its zone. Floating times and dates are read as UTC,
    /// as ical.js does; the calendar layer decides which real zone they belong to.
    public func unixTime() throws -> Int {
        try WorkingTime(self).toUnixTime()
    }

    /// The zone's offset from UTC in seconds at this wall-clock time (0 for floating and UTC).
    public func utcOffset() throws -> Int {
        try WorkingTime(self).utcOffset()
    }

    /// This time plus a duration, added field by field on the wall clock as ical.js does.
    public func adding(_ duration: ICalDuration) -> ICalTime {
        let time = WorkingTime(self)
        time.addDuration(duration)
        return time.snapshot
    }

    /// The same instant on another zone's wall clock (`ICAL.Time#convertToZone`).
    public func converted(to zone: ICalZone) throws -> ICalTime {
        try WorkingTime(self).convertToZone(zone).snapshot
    }

    /// The same wall-clock fields in another zone.
    public func replacingZone(_ zone: ICalZone) -> ICalTime {
        ICalTime(written: written, zone: zone)
    }

    /// 1 = Sunday ... 7 = Saturday.
    public var dayOfWeek: Int {
        WorkingTime(self).dayOfWeek()
    }
}

public enum ICalRecurrenceError: Error, Sendable, Equatable {
    /// A value ical.js refuses to parse.
    case invalidValue(String)
    /// A rule ical.js throws on when it is expanded.
    case invalidRule(String)
    /// The series can't be expanded, e.g. it has no DTSTART.
    case invalidSeries(String)
    /// An RDATE with a PERIOD value was reached. ical.js returns the period itself as the
    /// occurrence, and the server's code then fails on it.
    case periodOccurrence
    /// A guard of this port, not of ical.js: a VTIMEZONE rule produced too many changes.
    case timeZoneTooLarge
}

/// `parseInt(string, 10)` followed by the NaN check of ical.js's `strictParseInt`.
func strictParseInt(_ string: String) throws -> Int {
    guard let value = jsParseInt(string) else {
        throw ICalRecurrenceError.invalidValue("Could not extract integer from \"\(string)\"")
    }
    return value
}

/// JavaScript's `parseInt(string, 10)`: leading white space, an optional sign, then as many
/// digits as there are. `nil` stands for NaN.
func jsParseInt(_ string: String) -> Int? {
    var scalars = Substring(string).unicodeScalars
    while let first = scalars.first, isJSWhiteSpace(first) {
        scalars.removeFirst()
    }
    var negative = false
    if let first = scalars.first, first == "+" || first == "-" {
        negative = first == "-"
        scalars.removeFirst()
    }
    var value = 0
    var digits = 0
    for scalar in scalars {
        guard scalar.value >= 48 && scalar.value <= 57 else { break }
        let (product, overflow1) = value.multipliedReportingOverflow(by: 10)
        let (sum, overflow2) = product.addingReportingOverflow(Int(scalar.value) - 48)
        // Far beyond any calendar value; JavaScript would carry on as a float.
        if overflow1 || overflow2 { return negative ? Int.min : Int.max }
        value = sum
        digits += 1
    }
    if digits == 0 { return nil }
    return negative ? -value : value
}

func isJSWhiteSpace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F,
        0x205F, 0x3000, 0xFEFF:
        return true
    default:
        return false
    }
}
