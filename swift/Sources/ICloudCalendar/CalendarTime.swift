public import Foundation

/// The dates and times the calendar tools take and show, read and written as the TypeScript server
/// does.
public enum CalendarTime {
    /// True if `timeZone` is an IANA zone (or `UTC`) that this system knows.
    public static func isTimeZone(_ timeZone: String) -> Bool {
        ZoneClock.isValidTimeZone(timeZone)
    }

    /// Reads a tool argument: an ISO 8601 date (`2026-12-03`, the start of that day) or date and
    /// time. A date, or a time without an offset, is read in `timeZone`. Nil when it is neither.
    public static func instant(_ value: String, in timeZone: String) -> Date? {
        let text = Array(Values.trim(value).utf8)
        var reader = Digits(text)

        if text.count == 10 || (text.count >= 16 && text[10] == UInt8(ascii: "T") && !hasZone(text)) {
            guard let year = reader.number(4), reader.skip("-"), let month = reader.number(2),
                reader.skip("-"),
                let day = reader.number(2)
            else { return nil }
            var wall = WallClock(year: year, month: month, day: day)
            if !reader.atEnd {
                guard reader.skip("T"), let hour = reader.number(2), reader.skip(":"),
                    let minute = reader.number(2)
                else { return nil }
                wall.hour = hour
                wall.minute = minute
                if reader.skip(":") {
                    guard let second = reader.number(2) else { return nil }
                    wall.second = second
                    if reader.skip(".") {
                        guard reader.fraction() != nil else { return nil }
                    }
                }
                guard reader.atEnd else { return nil }
            }
            guard isReal(wall), let epoch = try? ZoneClock.epoch(of: wall, in: timeZone) else { return nil }
            return EventReader.date(epoch)
        }
        guard hasZone(text), text.contains(UInt8(ascii: "T")) else { return nil }
        return zoned(text).map(EventReader.date)
    }

    /// Whether the text ends in `Z` or an offset such as `+01:00` or `-0800`.
    private static func hasZone(_ text: [UInt8]) -> Bool {
        guard let last = text.last else { return false }
        if last == UInt8(ascii: "Z") || last == UInt8(ascii: "z") { return true }
        func digits(_ range: Range<Int>) -> Bool {
            range.lowerBound >= 0
                && text[range].allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        }
        func sign(_ index: Int) -> Bool {
            index >= 0 && (text[index] == UInt8(ascii: "+") || text[index] == UInt8(ascii: "-"))
        }
        let n = text.count
        if n >= 5, digits(n - 4..<n), sign(n - 5) { return true }
        return n >= 6 && digits(n - 2..<n) && text[n - 3] == UInt8(ascii: ":") && digits(n - 5..<n - 3)
            && sign(n - 6)
    }

    /// True if the fields name a real calendar date and time.
    private static func isReal(_ w: WallClock) -> Bool {
        guard w.hour < 24, w.minute < 60, w.second < 60,
            let back = try? ZoneClock.wallClock(at: ZoneClock.utcMilliseconds(w), in: "UTC")
        else { return false }
        return back.year == w.year && back.month == w.month && back.day == w.day
    }

    /// A date and time with a zone, as JavaScript's `Date.parse` reads the ISO form: a day past the
    /// end of its month rolls into the next, and `24:00` is the next midnight.
    private static func zoned(_ text: [UInt8]) -> Int? {
        var reader = Digits(text)
        var sign = 1
        var yearDigits = 4
        if reader.skip("+") {
            yearDigits = 6
        } else if reader.skip("-") {
            yearDigits = 6
            sign = -1
        }
        guard let year = reader.number(yearDigits), reader.skip("-"), let month = reader.number(2),
            reader.skip("-"), let day = reader.number(2), reader.skip("T") || reader.skip("t"),
            let hour = reader.number(2), reader.skip(":"), let minute = reader.number(2)
        else { return nil }
        var second = 0
        var milliseconds = 0
        if reader.skip(":") {
            guard let value = reader.number(2) else { return nil }
            second = value
            if reader.skip(".") {
                guard let fraction = reader.fraction() else { return nil }
                milliseconds = fraction
            }
        }
        var offset = 0
        if reader.skip("Z") || reader.skip("z") {
            offset = 0
        } else {
            let direction = reader.skip("+") ? 1 : reader.skip("-") ? -1 : 0
            guard direction != 0, let hours = reader.number(2) else { return nil }
            _ = reader.skip(":")
            guard let minutes = reader.number(2), hours < 24, minutes < 60 else { return nil }
            offset = direction * (hours * 60 + minutes)
        }
        guard reader.atEnd, (1...12).contains(month), (1...31).contains(day), minute < 60, second < 60,
            hour < 24 || (hour == 24 && minute == 0 && second == 0 && milliseconds == 0)
        else { return nil }
        // Shifted by 400 years, which is a whole number of days, so the years 0 to 99 stay themselves.
        let shifted = WallClock(
            year: sign * year + 400, month: month, day: day, hour: hour, minute: minute, second: second)
        let cycle = 146_097 * 86_400_000
        return ZoneClock.utcMilliseconds(shifted) - cycle + milliseconds - offset * 60_000
    }

    /// ISO 8601 with the offset of `timeZone` at that instant, such as `2026-12-03T09:00:00+01:00`.
    /// In UTC when the zone is not known.
    public static func text(_ instant: Date, in timeZone: String) -> String {
        let epoch = EventReader.milliseconds(instant)
        return (try? ZoneClock.formatInstant(epoch, in: timeZone)) ?? ZoneClock.formatUTC(epoch)
    }

    /// A UTC instant as events show one: `2026-12-03T09:00:00Z`, with milliseconds only when there
    /// are some.
    public static func eventText(_ instant: Date) -> String {
        let text = utcText(instant)
        return text.hasSuffix(".000Z") ? text.dropLast(5) + "Z" : text
    }

    /// A UTC instant as JavaScript's `toISOString` writes it: `2026-12-03T09:00:00.000Z`.
    public static func utcText(_ instant: Date) -> String {
        let epoch = EventReader.milliseconds(instant)
        let whole = Int((Double(epoch) / 1000).rounded(.down)) * 1000
        let fraction = String(epoch - whole)
        let padded = String(repeating: "0", count: 3 - fraction.count) + fraction
        return ZoneClock.formatUTC(whole).dropLast() + "." + padded + "Z"
    }
}

/// Reads fixed runs of ASCII digits and single characters.
private struct Digits {
    let text: [UInt8]
    var index = 0

    init(_ text: [UInt8]) { self.text = text }

    var atEnd: Bool { index == text.count }

    mutating func number(_ count: Int) -> Int? {
        guard index + count <= text.count else { return nil }
        var value = 0
        for byte in text[index..<index + count] {
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        index += count
        return value
    }

    mutating func skip(_ character: Unicode.Scalar) -> Bool {
        guard index < text.count, text[index] == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    /// One or more digits after a decimal point, as whole milliseconds.
    mutating func fraction() -> Int? {
        var digits: [Int] = []
        while index < text.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text[index]) {
            digits.append(Int(text[index] - UInt8(ascii: "0")))
            index += 1
        }
        guard !digits.isEmpty else { return nil }
        let three = digits.prefix(3) + Array(repeating: 0, count: max(0, 3 - digits.count))
        return three.reduce(0) { $0 * 10 + $1 }
    }
}
