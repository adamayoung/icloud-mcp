/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/recur.js.

import Foundation

/// A RECUR value (the value of an RRULE): a port of `ICAL.Recur`.
///
/// Parsing accepts and rejects what `ICAL.Recur.fromString` does, including its quirks (see
/// `swift/docs/recurrence-parity.md`), because a rule ical.js rejects makes the event unreadable today.
public struct ICalRecurrenceRule: Sendable, Hashable, CustomStringConvertible {
    public enum Frequency: String, Sendable, CaseIterable {
        case secondly = "SECONDLY"
        case minutely = "MINUTELY"
        case hourly = "HOURLY"
        case daily = "DAILY"
        case weekly = "WEEKLY"
        case monthly = "MONTHLY"
        case yearly = "YEARLY"
    }

    /// One BY part. BYDAY keeps its values as written (`MO`, `-1FR`); the others are numbers.
    public enum Part: Sendable, Hashable {
        case numbers([Int])
        case days([String])
    }

    /// `nil` when the rule has no FREQ. ical.js parses such a rule and fails when it is expanded.
    public var frequency: Frequency?
    public var interval = 1
    /// 1 = Sunday ... 7 = Saturday. Monday unless WKST says otherwise.
    public var weekStart = WorkingTime.monday
    public var until: ICalTime?
    /// As written. ical.js treats 0 as "no COUNT" and a negative count as "no occurrences".
    public var count: Int?
    /// The BY parts by upper-case name, in the order they were first written.
    public private(set) var partNames: [String] = []
    private var partValues: [String: Part] = [:]

    static let numericParts: [String: (min: Double, max: Double)] = [
        "BYSECOND": (0, 60),
        "BYMINUTE": (0, 59),
        "BYHOUR": (0, 23),
        "BYMONTHDAY": (-31, 31),
        "BYYEARDAY": (-366, 366),
        "BYWEEKNO": (-53, 53),
        "BYMONTH": (1, 12),
        "BYSETPOS": (-366, 366),
    ]

    static let dayNumbers: [String: Int] = [
        "SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7,
    ]
    static let dayNames = ["", "SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    public init(frequency: Frequency?) {
        self.frequency = frequency
    }

    /// The numbers of a BY part, or `nil` when the rule doesn't have it.
    public func numbers(_ name: String) -> [Int]? {
        if case .numbers(let values) = partValues[name] { return values }
        return nil
    }

    /// The BYDAY values, or `nil` when the rule has none.
    public var days: [String]? {
        if case .days(let values) = partValues["BYDAY"] { return values }
        return nil
    }

    public func has(_ name: String) -> Bool {
        partValues[name] != nil
    }

    public mutating func setPart(_ name: String, _ part: Part?) {
        if let part {
            if partValues[name] == nil { partNames.append(name) }
            partValues[name] = part
        } else {
            partValues[name] = nil
            partNames.removeAll { $0 == name }
        }
    }

    /// Parses the value of an RRULE, e.g. `FREQ=WEEKLY;BYDAY=MO,WE;COUNT=10`.
    public init(icalendar string: String) throws {
        for value in jsSplit(string, ";") {
            let parts = jsSplit(value, "=")
            let ucname = parts[0].uppercased()
            let lcname = parts[0].lowercased()
            let value: String? = parts.count > 1 ? parts[1] : nil

            if ucname == "BYDAY" || ICalRecurrenceRule.numericParts[ucname] != nil {
                guard let value else {
                    throw ICalRecurrenceError.invalidValue("\(ucname) has no value")
                }
                let partArr = jsSplit(value, ",")
                if ucname == "BYDAY" {
                    var seen: [String] = []
                    for part in partArr {
                        guard ICalRecurrenceRule.isValidByDayPart(part) else {
                            throw ICalRecurrenceError.invalidValue("invalid BYDAY value \"\(part)\"")
                        }
                        if !seen.contains(part) { seen.append(part) }
                    }
                    setPart(ucname, .days(seen))
                } else {
                    var seen: [Int] = []
                    for part in partArr {
                        let number = try ICalRecurrenceRule.parseNumericValue(ucname, part)
                        if !seen.contains(number) { seen.append(number) }
                    }
                    setPart(ucname, .numbers(seen))
                }
            } else if ucname == "FREQ" {
                guard let value, let frequency = Frequency(rawValue: value) else {
                    throw ICalRecurrenceError.invalidValue("invalid frequency \"\(value ?? "undefined")\"")
                }
                self.frequency = frequency
            } else if ucname == "COUNT" {
                count = try strictParseInt(value ?? "undefined")
            } else if ucname == "INTERVAL" {
                interval = try strictParseInt(value ?? "undefined")
                if interval < 1 {
                    // 0 or negative values are not allowed, some engines seem to generate it
                    // though. Assume 1 instead.
                    interval = 1
                }
            } else if ucname == "UNTIL" {
                guard let value else {
                    throw ICalRecurrenceError.invalidValue("UNTIL has no value")
                }
                let jcal =
                    value.utf16.count > 10
                    ? ICalTime.dateTimeFromICAL(value) : ICalTime.dateFromICAL(value)
                until = try ICalTime(jcal: jcal)
            } else if ucname == "WKST" {
                guard let value, let day = ICalRecurrenceRule.dayNumbers[value] else {
                    throw ICalRecurrenceError.invalidValue("invalid WKST value \"\(value ?? "undefined")\"")
                }
                weekStart = day
            } else if lcname == "parts" {
                // ical.js copies an unknown part onto the rule object under its lower-case name.
                // This one replaces the object holding the BY parts, and expanding then throws.
                throw ICalRecurrenceError.invalidValue("PARTS is not a rule part")
            }
            // Other unknown parts are kept by ical.js and have no effect on expansion.
        }
    }

    /// `/^([+-])?(5[0-3]|[1-4][0-9]|[1-9])?(SU|MO|TU|WE|TH|FR|SA)$/`
    static func isValidByDayPart(_ value: String) -> Bool {
        var chars = Array(value.unicodeScalars)
        guard chars.count >= 2 else { return false }
        let name = String(String.UnicodeScalarView(chars.suffix(2)))
        guard dayNumbers[name] != nil else { return false }
        chars.removeLast(2)
        if let first = chars.first, first == "+" || first == "-" {
            chars.removeFirst()
        }
        func digit(_ scalar: Unicode.Scalar) -> Int? {
            scalar.value >= 48 && scalar.value <= 57 ? Int(scalar.value) - 48 : nil
        }
        switch chars.count {
        case 0:
            return true
        case 1:
            guard let d = digit(chars[0]) else { return false }
            return d >= 1
        case 2:
            guard let tens = digit(chars[0]), let ones = digit(chars[1]) else { return false }
            return (tens >= 1 && tens <= 4) || (tens == 5 && ones <= 3)
        default:
            return false
        }
    }

    /// ical.js's `parseNumericValue`. The range is checked on the text converted as a JavaScript
    /// number while the stored value comes from `parseInt`, so `3x` passes as 3 and `1e3` fails.
    static func parseNumericValue(_ type: String, _ value: String) throws -> Int {
        var result = value
        if value.first == "+" {
            result = String(value.dropFirst())
        }
        let parsed = try strictParseInt(result)

        guard let range = numericParts[type] else { return parsed }
        let number = jsNumber(value)
        if number < range.min {
            throw ICalRecurrenceError.invalidValue(
                "\(type): invalid value \"\(value)\" must be > \(range.min)")
        }
        if number > range.max {
            throw ICalRecurrenceError.invalidValue(
                "\(type): invalid value \"\(value)\" must be < \(range.max)")
        }
        return parsed
    }

    /// `ICAL.Recur.icalDayToNumericDay`.
    static func icalDayToNumericDay(_ string: String, _ aWeekStart: Int = 0) -> Int {
        let firstDow = aWeekStart != 0 ? aWeekStart : WorkingTime.sunday
        return (((dayNumbers[string] ?? 0) - firstDow + 7) % 7) + 1
    }

    /// `ICAL.Recur.numericDayToIcalDay`.
    static func numericDayToIcalDay(_ num: Int, _ aWeekStart: Int = 0) -> String {
        let firstDow = aWeekStart != 0 ? aWeekStart : WorkingTime.sunday
        var dow = num + firstDow - WorkingTime.sunday
        if dow > 7 {
            dow -= 7
        }
        return dow >= 1 && dow <= 7 ? dayNames[dow] : ""
    }

    /// `ICAL.Recur#toString`: the rule as ical.js writes it back, which is what the server reports
    /// as an event's `recurrenceRule`.
    public var description: String {
        var str = "FREQ=" + (frequency?.rawValue ?? "null")
        if let count, count != 0 {
            str += ";COUNT=\(count)"
        }
        if interval > 1 {
            str += ";INTERVAL=\(interval)"
        }
        for name in partNames {
            switch partValues[name] {
            case .numbers(let values):
                str += ";\(name)=" + values.map(String.init).joined(separator: ",")
            case .days(let values):
                str += ";\(name)=" + values.joined(separator: ",")
            case nil:
                break
            }
        }
        if let until {
            str += ";UNTIL=" + until.icalendarText
        }
        if weekStart != WorkingTime.defaultWeekStart {
            str += ";WKST=" + ICalRecurrenceRule.numericDayToIcalDay(weekStart)
        }
        return str
    }

    /// Starts expanding the rule from an event's start.
    public func iterator(start: ICalTime) throws -> ICalRecurrenceIterator {
        try ICalRecurrenceIterator(rule: self, start: start)
    }
}

/// `String.prototype.split` with a one-character separator: always at least one piece. It splits
/// by Unicode scalar, because a separator followed by a combining mark is still a separator.
func jsSplit(_ string: String, _ separator: Unicode.Scalar) -> [String] {
    string.unicodeScalars.split(separator: separator, omittingEmptySubsequences: false)
        .map { String(String.UnicodeScalarView($0)) }
}

/// JavaScript's `Number(string)`, as far as a comparison needs it. NaN compares false both ways.
func jsNumber(_ string: String) -> Double {
    let trimmed = String(
        String.UnicodeScalarView(
            string.unicodeScalars.drop(while: isJSWhiteSpace).reversed().drop(while: isJSWhiteSpace)
                .reversed()))
    if trimmed.isEmpty { return 0 }
    let lower = trimmed.lowercased()
    for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where lower.hasPrefix(prefix) {
        let digits = lower.dropFirst(2)
        if digits.isEmpty { return .nan }
        var value = 0.0
        for char in digits {
            guard let digit = char.hexDigitValue, digit < radix else { return .nan }
            value = value * Double(radix) + Double(digit)
        }
        return value
    }
    var body = Substring(trimmed)
    var sign = 1.0
    if let first = body.first, first == "+" || first == "-" {
        sign = first == "-" ? -1 : 1
        body = body.dropFirst()
    }
    if body == "Infinity" { return sign * .infinity }
    // StrDecimalLiteral: digits, optional fraction, optional exponent. ASCII only.
    var index = body.startIndex
    var mantissaDigits = 0
    func isDigit(_ char: Character) -> Bool { char.isASCII && char.isNumber }
    while index < body.endIndex, isDigit(body[index]) {
        mantissaDigits += 1
        index = body.index(after: index)
    }
    if index < body.endIndex, body[index] == "." {
        index = body.index(after: index)
        while index < body.endIndex, isDigit(body[index]) {
            mantissaDigits += 1
            index = body.index(after: index)
        }
    }
    if mantissaDigits == 0 { return .nan }
    if index < body.endIndex, body[index] == "e" || body[index] == "E" {
        index = body.index(after: index)
        if index < body.endIndex, body[index] == "+" || body[index] == "-" {
            index = body.index(after: index)
        }
        var exponentDigits = 0
        while index < body.endIndex, isDigit(body[index]) {
            exponentDigits += 1
            index = body.index(after: index)
        }
        if exponentDigits == 0 { return .nan }
    }
    if index != body.endIndex { return .nan }
    var text = String(body)
    if text.hasPrefix(".") { text = "0" + text }
    if text.hasSuffix(".") { text += "0" }
    text = text.replacingOccurrences(of: ".e", with: ".0e").replacingOccurrences(of: ".E", with: ".0E")
    return sign * (Double(text) ?? .nan)
}
