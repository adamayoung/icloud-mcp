// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Ported from ical.js 2.2.1 (https://github.com/kewisch/ical.js).
// Portions Copyright (C) Philipp Kewisch

/// Checks and tidies the text of an RRULE as ical.js does while parsing a file. It only deals in
/// text: the recurrence engine has the type that means something.
enum RecurrenceText {
    static func normalize(_ rule: String) throws(ICalParseError) -> String {
        var parts: [(name: String, value: String)] = []
        var positions: [String: Int] = [:]
        for field in split(rule, ";") {
            let sides = split(field, "=")
            let name = sides[0].uppercased()
            // A part without "=" (a trailing semicolon, say) has the value JavaScript's
            // `undefined` prints as. Known parts always refuse that.
            let value = try normalize(name, sides.count > 1 ? sides[1] : nil) ?? "undefined"
            if let index = positions[name] {
                parts[index].value = value
            } else {
                positions[name] = parts.count
                parts.append((name, value))
            }
        }
        return parts.map { "\($0.name)=\($0.value)" }.joined(separator: ";")
    }

    private static let numberRanges: [String: ClosedRange<Double>] = [
        "BYSECOND": 0...60, "BYMINUTE": 0...59, "BYHOUR": 0...23, "BYMONTHDAY": -31...31,
        "BYYEARDAY": -366...366, "BYWEEKNO": -53...53, "BYMONTH": 1...12, "BYSETPOS": -366...366,
    ]
    private static let frequencies: Set = [
        "SECONDLY", "MINUTELY", "HOURLY", "DAILY", "WEEKLY", "MONTHLY", "YEARLY",
    ]
    private static let weekdays: Set = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    private static func normalize(
        _ name: String, _ value: String?
    ) throws(ICalParseError) -> String? {
        if let range = numberRanges[name] {
            guard let value else { throw .invalidRecurrence }
            return try unique(split(value, ",")) { number throws(ICalParseError) in
                try self.number(number, in: range)
            }
        }
        switch name {
        case "BYDAY":
            guard let value else { throw .invalidRecurrence }
            return try unique(split(value, ",")) { day throws(ICalParseError) in
                guard isWeekdayPart(day) else { throw .invalidRecurrence }
                return day
            }
        case "FREQ":
            guard let value, frequencies.contains(value) else { throw .invalidRecurrence }
            return value
        case "COUNT", "INTERVAL":
            guard let value, let number = JavaScriptNumber.parseInt(value) else {
                throw .invalidRecurrence
            }
            return JavaScriptNumber.format(name == "INTERVAL" ? max(number, 1) : number)
        case "UNTIL":
            guard let value else { throw .invalidRecurrence }
            let text = UTF16Text(value)
            let held =
                text.count > 10 ? ValueCodec.decodeDateTime(text) : ValueCodec.decodeDate(text)
            return
                (held.count > 10 ? ValueCodec.encodeDateTime(held) : ValueCodec.encodeDate(held))
                .string
        case "WKST":
            guard let value, weekdays.contains(value) else { throw .invalidRecurrence }
            return value
        default: return value
        }
    }

    private static func split(_ text: String, _ separator: Unicode.Scalar) -> [String] {
        text.unicodeScalars.split(separator: separator, omittingEmptySubsequences: false)
            .map { String($0) }
    }

    private static func unique(
        _ values: [String], _ transform: (String) throws(ICalParseError) -> String
    ) throws(ICalParseError) -> String {
        var seen: [String] = []
        for value in values {
            let next = try transform(value)
            if !seen.contains(next) { seen.append(next) }
        }
        return seen.joined(separator: ",")
    }

    private static func number(
        _ text: String, in range: ClosedRange<Double>
    ) throws(ICalParseError) -> String {
        let unsigned = text.hasPrefix("+") ? String(text.dropFirst()) : text
        guard let number = JavaScriptNumber.parseInt(unsigned) else { throw .invalidRecurrence }
        // ical.js range-checks the whole text as a number, so "99x" passes where "99" doesn't.
        if let whole = Double(text), !range.contains(whole) { throw .invalidRecurrence }
        return JavaScriptNumber.format(number)
    }

    /// `MO`, `2MO`, `-1FR`: an optional sign, an optional week from 1 to 53, and a weekday.
    private static func isWeekdayPart(_ text: String) -> Bool {
        guard weekdays.contains(String(text.suffix(2))) else { return false }
        var week = text.dropLast(2)
        if let sign = week.first, sign == "+" || sign == "-" { week.removeFirst() }
        if week.isEmpty { return true }
        guard week.first != "0", week.allSatisfy({ $0.isASCII && $0.isNumber }),
            let number = Int(week)
        else { return false }
        return (1...53).contains(number)
    }
}
