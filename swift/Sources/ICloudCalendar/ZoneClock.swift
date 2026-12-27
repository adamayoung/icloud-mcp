import Foundation

/// Wall-clock fields, with `month` counted from 1.
struct WallClock: Sendable, Equatable {
    var year: Int
    var month: Int
    var day: Int
    var hour = 0
    var minute = 0
    var second = 0
}

/// A zone name the system's zone data does not know.
struct UnknownTimeZone: Error {}

/// Time zone arithmetic on the system's zone data, never on the host's own zone. Instants are
/// milliseconds since 1970, as the TypeScript server counts them, so the two can be compared.
enum ZoneClock {
    /// True if `timeZone` is an IANA zone (or `UTC`) that this system knows.
    static func isValidTimeZone(_ timeZone: String) -> Bool {
        zone(timeZone) != nil
    }

    private static func zone(_ name: String) -> TimeZone? {
        guard name.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) else { return nil }
        // Foundation also takes abbreviations such as "PST", which are not zone names.
        guard name.contains("/") || plainNames.contains(name.uppercased()) else { return nil }
        return TimeZone(identifier: name)
    }

    /// Zone names without a slash that the IANA data defines.
    private static let plainNames: Set<String> = [
        "UTC", "GMT", "UCT", "ZULU", "UNIVERSAL", "GREENWICH", "GMT0", "GMT+0", "GMT-0", "CET", "CST6CDT",
        "CUBA", "EET", "EGYPT", "EIRE", "EST", "EST5EDT", "GB", "GB-EIRE", "HONGKONG", "HST", "ICELAND",
        "IRAN", "ISRAEL", "JAMAICA", "JAPAN", "KWAJALEIN", "LIBYA", "MET", "MST", "MST7MDT", "NAVAJO", "NZ",
        "NZ-CHAT", "POLAND", "PORTUGAL", "PRC", "PST8PDT", "ROC", "ROK", "SINGAPORE", "TURKEY", "W-SU", "WET",
    ]

    private static func require(_ name: String) throws -> TimeZone {
        guard let zone = zone(name) else { throw UnknownTimeZone() }
        return zone
    }

    /// Milliseconds for wall-clock fields read as UTC. Fields past their range roll over.
    static func utcMilliseconds(_ w: WallClock) -> Int {
        // JavaScript's Date.UTC reads the years 0 to 99 as 1900 to 1999.
        let year = (0...99).contains(w.year) ? w.year + 1900 : w.year
        let monthIndex = w.month - 1
        let y = year + floorDivide(monthIndex, 12)
        let m = monthIndex - floorDivide(monthIndex, 12) * 12 + 1
        let days = daysFromCivil(y, m, 1) + (w.day - 1)
        return (((days * 24 + w.hour) * 60 + w.minute) * 60 + w.second) * 1000
    }

    private static func floorDivide(_ a: Int, _ b: Int) -> Int {
        Int((Double(a) / Double(b)).rounded(.down))
    }

    /// Days since 1970-01-01 of a date in the proleptic Gregorian calendar.
    private static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = floorDivide(y, 400)
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The wall clock at an instant that is already shifted into its zone.
    private static func civil(_ shiftedMilliseconds: Int) -> WallClock {
        let seconds = floorDivide(shiftedMilliseconds, 1000)
        let days = floorDivide(seconds, 86_400)
        let secondOfDay = seconds - days * 86_400
        let z = days + 719_468
        let era = floorDivide(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let mp = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return WallClock(
            year: year, month: month, day: day,
            hour: secondOfDay / 3600, minute: secondOfDay % 3600 / 60, second: secondOfDay % 60)
    }

    /// The wall clock in `timeZone` at the instant `epoch`.
    static func wallClock(at epoch: Int, in timeZone: String) throws -> WallClock {
        let zone = try require(timeZone)
        let date = Date(timeIntervalSince1970: Double(floorDivide(epoch, 1000)))
        return civil(epoch + zone.secondsFromGMT(for: date) * 1000)
    }

    /// Offset of `timeZone` from UTC at `epoch`, in minutes, east positive.
    static func offsetMinutes(at epoch: Int, in timeZone: String) throws -> Int {
        let wholeSecond = floorDivide(epoch, 1000) * 1000
        let wall = utcMilliseconds(try wallClock(at: wholeSecond, in: timeZone))
        return roundedMinutes(wall - wholeSecond)
    }

    /// JavaScript's `Math.round` of milliseconds over a minute: halves go up.
    private static func roundedMinutes(_ milliseconds: Int) -> Int {
        Int((Double(milliseconds) / 60_000 + 0.5).rounded(.down))
    }

    /// The instant at which the wall clock in `timeZone` reads `wall`. In an overlap the earlier
    /// instant wins; in a gap the offset from before the gap is used, so 01:30 becomes 02:30
    /// (RFC 5545 section 3.3.5).
    static func epoch(of wall: WallClock, in timeZone: String) throws -> Int {
        let naive = utcMilliseconds(wall)
        let before = try offsetMinutes(at: naive - 12 * 3_600_000, in: timeZone)
        let after = try offsetMinutes(at: naive + 12 * 3_600_000, in: timeZone)
        var candidates: [Int] = []
        for offset in before == after ? [before] : [before, after] {
            let epoch = naive - offset * 60_000
            if utcMilliseconds(try wallClock(at: epoch, in: timeZone)) == naive { candidates.append(epoch) }
        }
        return candidates.min() ?? naive - before * 60_000
    }

    // MARK: Text

    private static func pad(_ value: Int, _ width: Int = 2) -> String {
        let digits = String(abs(value))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// `YYYY-MM-DD`
    static func formatDate(year: Int, month: Int, day: Int) -> String {
        "\(pad(year, 4))-\(pad(month))-\(pad(day))"
    }

    private static func formatWallClock(_ w: WallClock) -> String {
        "\(formatDate(year: w.year, month: w.month, day: w.day))T\(pad(w.hour)):\(pad(w.minute)):\(pad(w.second))"
    }

    /// ISO 8601 with the offset of `timeZone` at that instant, such as `2026-12-03T09:00:00+01:00`.
    static func formatInstant(_ epoch: Int, in timeZone: String) throws -> String {
        formatWithOffset(try wallClock(at: epoch, in: timeZone), epoch)
    }

    /// The wall clock `w` at the instant `epoch`, with the offset between them.
    static func formatWithOffset(_ w: WallClock, _ epoch: Int) -> String {
        let wholeSecond = floorDivide(epoch, 1000) * 1000
        let offset = roundedMinutes(utcMilliseconds(w) - wholeSecond)
        return "\(formatWallClock(w))\(offset < 0 ? "-" : "+")\(pad(offset / 60)):\(pad(offset % 60))"
    }

    /// A time with no zone at all, such as `2026-12-03T09:00:00`.
    static func formatFloating(_ w: WallClock) -> String {
        formatWallClock(w)
    }

    /// A UTC instant as JavaScript's `toISOString` writes it, without milliseconds:
    /// `2026-12-03T09:00:00Z`. Years outside 0 to 9999 get a sign and six digits.
    static func formatUTC(_ epoch: Int) -> String {
        let w = civil(epoch)
        let year =
            (0...9999).contains(w.year) ? pad(w.year, 4) : "\(w.year < 0 ? "-" : "+")\(pad(w.year, 6))"
        return "\(year)-\(pad(w.month))-\(pad(w.day))T\(pad(w.hour)):\(pad(w.minute)):\(pad(w.second))Z"
    }

    /// CalDAV `time-range` form: `20261203T090000Z`.
    static func formatCalDAV(_ epoch: Int) -> String {
        formatUTC(epoch).filter { $0 != "-" && $0 != ":" }
    }
}
