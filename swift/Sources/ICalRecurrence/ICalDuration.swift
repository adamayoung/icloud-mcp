/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/duration.js.

/// A DURATION value.
public struct ICalDuration: Sendable, Hashable, CustomStringConvertible {
    public var weeks = 0
    public var days = 0
    public var hours = 0
    public var minutes = 0
    public var seconds = 0
    public var isNegative = false

    public init(
        weeks: Int = 0, days: Int = 0, hours: Int = 0, minutes: Int = 0, seconds: Int = 0,
        isNegative: Bool = false
    ) {
        self.weeks = weeks
        self.days = days
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.isNegative = isNegative
    }

    /// `ICAL.Duration.fromSeconds`: whole weeks when the days divide by seven, else days.
    public init(seconds aSeconds: Int) {
        var secs = abs(aSeconds)
        isNegative = aSeconds < 0
        days = secs / 86400
        if days % 7 == 0 {
            weeks = days / 7
            days = 0
        } else {
            weeks = 0
        }
        secs -= (days + 7 * weeks) * 86400
        hours = secs / 3600
        secs -= hours * 3600
        minutes = secs / 60
        secs -= minutes * 60
        seconds = secs
    }

    /// Parses a DURATION value such as `PT1H30M` or `-P1D` the way `ICAL.Duration.fromString` does.
    public init(icalendar text: String) throws {
        var rest = Substring(text).unicodeScalars
        var chunks = 0
        while let pos = rest.firstIndex(where: { "PDWHMTS".unicodeScalars.contains($0) }) {
            let letter = rest[pos]
            let numeric = String(rest[rest.startIndex..<pos])
            rest = rest[rest.index(after: pos)...]

            let target: WritableKeyPath<ICalDuration, Int>?
            switch letter {
            case "P":
                isNegative = numeric == "-"
                target = nil
            case "D": target = \.days
            case "W": target = \.weeks
            case "H": target = \.hours
            case "M": target = \.minutes
            case "S": target = \.seconds
            default:
                // "T" separates the date part from the time part and doesn't count.
                continue
            }
            chunks += 1
            if let target {
                if numeric.isEmpty {
                    throw ICalRecurrenceError.invalidValue(
                        "invalid duration value: Missing number before \"\(letter)\"")
                }
                guard let number = jsParseInt(numeric) else {
                    throw ICalRecurrenceError.invalidValue(
                        "invalid duration value: Invalid number \"\(numeric)\" before \"\(letter)\"")
                }
                self[keyPath: target] = number
            }
        }
        if chunks < 2 {
            throw ICalRecurrenceError.invalidValue(
                "invalid duration value: Not enough duration components in \"\(text)\"")
        }
    }

    /// `ICAL.Duration#toSeconds`.
    public var totalSeconds: Int {
        let total = seconds + 60 * minutes + 3600 * hours + 86400 * days + 7 * 86400 * weeks
        return isNegative ? -total : total
    }

    /// `ICAL.Duration#toString`.
    public var description: String {
        if totalSeconds == 0 {
            return "PT0S"
        }
        var str = ""
        if isNegative { str += "-" }
        str += "P"
        var hasWeeks = false
        if weeks != 0 {
            if days != 0 || hours != 0 || minutes != 0 || seconds != 0 {
                str += "\(weeks * 7 + days)D"
            } else {
                str += "\(weeks)W"
                hasWeeks = true
            }
        } else if days != 0 {
            str += "\(days)D"
        }
        if !hasWeeks {
            if hours != 0 || minutes != 0 || seconds != 0 {
                str += "T"
                if hours != 0 { str += "\(hours)H" }
                if minutes != 0 { str += "\(minutes)M" }
                if seconds != 0 { str += "\(seconds)S" }
            }
        }
        return str
    }
}
