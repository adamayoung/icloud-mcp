/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/time.js.

/// The mutable time the recurrence code computes with: a line-for-line port of `ICAL.Time`.
///
/// It is a class on purpose. ical.js normalises a time lazily (several fields can be set before
/// the next read folds overflow into the larger units), hands out shared references, and caches
/// the Unix time. The iterator's results depend on all three, so this type keeps them. It never
/// leaves the module: the public API speaks `ICalTime`.
final class WorkingTime {
    struct Fields: Sendable, Hashable {
        var year = 0
        var month = 1
        var day = 1
        var hour = 0
        var minute = 0
        var second = 0
        var isDate = false
    }

    static let sunday = 1
    static let monday = 2
    static let thursday = 5
    static let defaultWeekStart = 2

    static let daysInYearPassedMonth: [[Int]] = [
        [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365],
        [0, 31, 60, 91, 121, 152, 182, 213, 244, 274, 305, 335, 366],
    ]

    private var time = Fields()
    private var pendingNormalization = false
    private var cachedUnixTime: Int?
    /// Assigning the zone does not clear the cached Unix time, as in ical.js.
    var zone: ICalZone = .floating

    /// `new ICAL.Time()`.
    init() {}

    /// `new ICAL.Time({ year, month, day, hour?, minute?, second?, isDate? }, zone)`. A time built
    /// without an hour is a date, as in ical.js.
    init(
        year: Int, month: Int, day: Int, hour: Int? = nil, minute: Int? = nil, second: Int? = nil,
        isDate: Bool? = nil, zone: ICalZone = .floating
    ) {
        self.year = year
        self.month = month
        self.day = day
        if let hour { self.hour = hour }
        if let minute { self.minute = minute }
        if let second { self.second = second }
        self.zone = zone
        self.isDate = isDate ?? (hour == nil)
    }

    /// A fresh `ICAL.Time` with a value's fields as they were written.
    convenience init(_ value: ICalTime) {
        self.init(written: value.written, zone: value.zone)
    }

    convenience init(written fields: Fields, zone: ICalZone) {
        if fields.isDate {
            self.init(year: fields.year, month: fields.month, day: fields.day, isDate: true, zone: zone)
        } else {
            self.init(
                year: fields.year, month: fields.month, day: fields.day, hour: fields.hour,
                minute: fields.minute, second: fields.second, isDate: false, zone: zone)
        }
    }

    /// The fields as they stand, without normalising them.
    var rawFields: Fields { time }

    /// A normalised, immutable copy for the public API.
    var snapshot: ICalTime { ICalTime(self) }

    // MARK: Fields

    var year: Int {
        get { get(\.year) }
        set { set(\.year, newValue) }
    }
    var month: Int {
        get { get(\.month) }
        set { set(\.month, newValue) }
    }
    var day: Int {
        get { get(\.day) }
        set { set(\.day, newValue) }
    }
    var hour: Int {
        get { get(\.hour) }
        set { set(\.hour, newValue) }
    }
    var minute: Int {
        get { get(\.minute) }
        set { set(\.minute, newValue) }
    }
    var second: Int {
        get { get(\.second) }
        set { set(\.second, newValue) }
    }
    var isDate: Bool {
        get {
            normalizeIfPending()
            return time.isDate
        }
        set {
            // Becoming a date: fold the time of day into the date first, so that zeroing it afterwards
            // doesn't lose a day.
            if newValue && !time.isDate {
                adjust(0, 0, 0, 0)
            }
            cachedUnixTime = nil
            pendingNormalization = true
            time.isDate = newValue
        }
    }

    private func normalizeIfPending() {
        if pendingNormalization {
            if time.isDate {
                time.hour = 0
                time.minute = 0
                time.second = 0
            }
            adjust(0, 0, 0, 0)
            pendingNormalization = false
        }
    }

    private func get(_ field: KeyPath<Fields, Int>) -> Int {
        normalizeIfPending()
        return time[keyPath: field]
    }

    private func set(_ field: WritableKeyPath<Fields, Int>, _ value: Int) {
        cachedUnixTime = nil
        pendingNormalization = true
        time[keyPath: field] = value
    }

    /// Copies the raw fields, not the normalised ones, as `new Time(this._time, this.zone)` does.
    func clone() -> WorkingTime {
        let copy = WorkingTime()
        copy.year = time.year
        copy.month = time.month
        copy.day = time.day
        copy.hour = time.hour
        copy.minute = time.minute
        copy.second = time.second
        copy.isDate = time.isDate
        copy.zone = zone
        return copy
    }

    // MARK: Calendar arithmetic

    static func isLeapYear(_ year: Int) -> Bool {
        if year <= 1752 {
            return year % 4 == 0
        }
        return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    static func daysInMonth(_ month: Int, _ year: Int) -> Int {
        let table = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        if month < 1 || month > 12 { return 30 }
        var days = table[month]
        if month == 2 && isLeapYear(year) { days += 1 }
        return days
    }

    static func fromDayOfYear(_ aDayOfYear: Int, _ aYear: Int) -> WorkingTime {
        var year = aYear
        var doy = aDayOfYear
        let tt = WorkingTime()
        var isLeap = isLeapYear(year) ? 1 : 0

        if doy < 1 {
            year -= 1
            isLeap = isLeapYear(year) ? 1 : 0
            doy += daysInYearPassedMonth[isLeap][12]
            return fromDayOfYear(doy, year)
        } else if doy > daysInYearPassedMonth[isLeap][12] {
            doy -= daysInYearPassedMonth[isLeap][12]
            year += 1
            return fromDayOfYear(doy, year)
        }

        tt.year = year
        tt.isDate = true

        var month = 11
        while month >= 0 {
            if doy > daysInYearPassedMonth[isLeap][month] {
                tt.month = month + 1
                tt.day = doy - daysInYearPassedMonth[isLeap][month]
                break
            }
            month -= 1
        }
        return tt
    }

    static func weekOneStarts(_ aYear: Int, _ aWeekStart: Int) -> WorkingTime {
        let t = WorkingTime(year: aYear, month: 1, day: 1, isDate: true)
        let dow = t.dayOfWeek()
        let wkst = aWeekStart != 0 ? aWeekStart : defaultWeekStart
        if dow > thursday {
            t.day += 7
        }
        if wkst > thursday {
            t.day -= 7
        }
        t.day -= dow - wkst
        return t
    }

    /// 1 = `aWeekStart` (Sunday unless given) ... 7.
    func dayOfWeek(_ aWeekStart: Int = 0) -> Int {
        let firstDow = aWeekStart != 0 ? aWeekStart : WorkingTime.sunday
        // Zeller's algorithm.
        let q = day
        let m = month + (month < 3 ? 12 : 0)
        let y = year - (month < 3 ? 1 : 0)
        var h = q + y + ((m + 1) * 26) / 10 + y / 4
        h += (y / 100) * 6 + y / 400
        // Normalize to 1 = wkst
        h = ((h + 7 - firstDow) % 7) + 1
        return h
    }

    func dayOfYear() -> Int {
        let isLeap = WorkingTime.isLeapYear(year) ? 1 : 0
        return WorkingTime.daysInYearPassedMonth[isLeap][month - 1] + day
    }

    func startDoyWeek(_ aFirstDayOfWeek: Int = 0) -> Int {
        let firstDow = aFirstDayOfWeek != 0 ? aFirstDayOfWeek : WorkingTime.sunday
        var delta = dayOfWeek() - firstDow
        if delta < 0 { delta += 7 }
        return dayOfYear() - delta
    }

    /// The day of this time's month on which the `aPos`th `aDayOfWeek` falls. The result can lie
    /// outside the month.
    func nthWeekDay(_ aDayOfWeek: Int, _ aPos: Int) -> Int {
        let daysInMonth = WorkingTime.daysInMonth(month, year)
        var weekday: Int
        var pos = aPos
        var start = 0
        let otherDay = clone()

        if pos >= 0 {
            otherDay.day = 1
            // Because 0 means no position has been given, 1 and 0 indicate the same day.
            if pos != 0 {
                pos -= 1
            }
            start = otherDay.day
            let startDow = otherDay.dayOfWeek()
            var offset = aDayOfWeek - startDow
            // Only go forward in time.
            if offset < 0 {
                offset += 7
            }
            start += offset
            start -= aDayOfWeek
            weekday = aDayOfWeek
        } else {
            otherDay.day = daysInMonth
            let endDow = otherDay.dayOfWeek()
            pos += 1
            weekday = endDow - aDayOfWeek
            if weekday < 0 {
                weekday += 7
            }
            weekday = daysInMonth - weekday
        }

        weekday += pos * 7
        return start + weekday
    }

    func isNthWeekDay(_ aDayOfWeek: Int, _ aPos: Int) -> Bool {
        let dow = dayOfWeek()
        if aPos == 0 && dow == aDayOfWeek {
            return true
        }
        return nthWeekDay(aDayOfWeek, aPos) == day
    }

    func weekNumber(_ aWeekStart: Int) throws -> Int {
        var week1: WorkingTime
        let dt = clone()
        dt.isDate = true
        var isoyear = year

        if dt.month == 12 && dt.day > 25 {
            week1 = WorkingTime.weekOneStarts(isoyear + 1, aWeekStart)
            if try dt.compare(week1) < 0 {
                week1 = WorkingTime.weekOneStarts(isoyear, aWeekStart)
            } else {
                isoyear += 1
            }
        } else {
            week1 = WorkingTime.weekOneStarts(isoyear, aWeekStart)
            if try dt.compare(week1) < 0 {
                isoyear -= 1
                week1 = WorkingTime.weekOneStarts(isoyear, aWeekStart)
            }
        }

        let daysBetween = try Double(dt.subtractDate(week1).totalSeconds) / 86400
        return Int((daysBetween / 7).rounded(.towardZero)) + 1
    }

    func addDuration(_ aDuration: ICalDuration) {
        let mult = aDuration.isNegative ? -1 : 1
        var second = self.second
        var minute = self.minute
        var hour = self.hour
        var day = self.day

        second += mult * aDuration.seconds
        minute += mult * aDuration.minutes
        hour += mult * aDuration.hours
        day += mult * aDuration.days
        day += mult * 7 * aDuration.weeks

        self.second = second
        self.minute = minute
        self.hour = hour
        self.day = day
        cachedUnixTime = nil
    }

    /// The wall-clock difference (each side read in its own zone).
    func subtractDate(_ aDate: WorkingTime) throws -> ICalDuration {
        let unixTime = try toUnixTime() + utcOffset()
        let other = try aDate.toUnixTime() + aDate.utcOffset()
        return ICalDuration(seconds: unixTime - other)
    }

    /// The difference between the two instants.
    func subtractDateTz(_ aDate: WorkingTime) throws -> ICalDuration {
        ICalDuration(seconds: try toUnixTime() - aDate.toUnixTime())
    }

    func compare(_ other: WorkingTime) throws -> Int {
        let a = try toUnixTime()
        let b = try other.toUnixTime()
        if a > b { return 1 }
        if b > a { return -1 }
        return 0
    }

    func convertToZone(_ zone: ICalZone) throws -> WorkingTime {
        let copy = clone()
        let zoneEquals = self.zone.tzid == zone.tzid
        if !isDate && !zoneEquals {
            try ICalZone.convertTime(copy, from: self.zone, to: zone)
        }
        copy.zone = zone
        return copy
    }

    func utcOffset() throws -> Int {
        switch zone {
        case .floating, .utc:
            return 0
        case .defined(let timeZone):
            return try timeZone.utcOffset(self)
        }
    }

    func toString() -> String {
        var result = "\(year)-\(pad2(month))-\(pad2(day))"
        if !isDate {
            result += "T\(pad2(hour)):\(pad2(minute)):\(pad2(second))"
            if zone == .utc {
                result += "Z"
            }
        }
        return result
    }

    /// Adds to the raw fields and folds overflow into the larger units. It neither normalises first
    /// nor clears a pending normalisation, as in ical.js.
    @discardableResult
    func adjust(_ aExtraDays: Int, _ aExtraHours: Int, _ aExtraMinutes: Int, _ aExtraSeconds: Int)
        -> WorkingTime
    {
        WorkingTime.adjust(&time, aExtraDays, aExtraHours, aExtraMinutes, aExtraSeconds)
        cachedUnixTime = nil
        return self
    }

    static func adjust(
        _ time: inout Fields, _ aExtraDays: Int, _ aExtraHours: Int, _ aExtraMinutes: Int,
        _ aExtraSeconds: Int
    ) {
        var minutesOverflow = 0
        var hoursOverflow = 0
        var daysOverflow = 0
        var yearsOverflow = 0

        if !time.isDate {
            let second = time.second + aExtraSeconds
            time.second = second % 60
            minutesOverflow = second / 60
            if time.second < 0 {
                time.second += 60
                minutesOverflow -= 1
            }

            let minute = time.minute + aExtraMinutes + minutesOverflow
            time.minute = minute % 60
            hoursOverflow = minute / 60
            if time.minute < 0 {
                time.minute += 60
                hoursOverflow -= 1
            }

            let hour = time.hour + aExtraHours + hoursOverflow
            time.hour = hour % 24
            daysOverflow = hour / 24
            if time.hour < 0 {
                time.hour += 24
                daysOverflow -= 1
            }
        }

        // Adjust month and year first, because we need to know what month the day is in before
        // adjusting it.
        if time.month > 12 {
            yearsOverflow = (time.month - 1) / 12
        } else if time.month < 1 {
            yearsOverflow = time.month / 12 - 1
        }

        time.year += yearsOverflow
        time.month -= 12 * yearsOverflow

        // Now take care of the days (and adjust month if needed)
        var day = time.day + aExtraDays + daysOverflow

        if day > 0 {
            while true {
                let daysInMonth = WorkingTime.daysInMonth(time.month, time.year)
                if day <= daysInMonth {
                    break
                }
                time.month += 1
                if time.month > 12 {
                    time.year += 1
                    time.month = 1
                }
                day -= daysInMonth
            }
        } else {
            while day <= 0 {
                if time.month == 1 {
                    time.year -= 1
                    time.month = 12
                } else {
                    time.month -= 1
                }
                day += WorkingTime.daysInMonth(time.month, time.year)
            }
        }

        time.day = day
    }

    func toUnixTime() throws -> Int {
        if let cachedUnixTime {
            return cachedUnixTime
        }
        let offset = try utcOffset()
        let seconds = dateUTC(year, month - 1, day, hour, minute, second - offset)
        cachedUnixTime = seconds
        return seconds
    }
}

/// `Date.UTC(...) / 1000`: seconds since the epoch for fields that may overflow their range.
/// Like JavaScript, a year from 0 to 99 means 1900 to 1999.
func dateUTC(_ year: Int, _ monthIndex: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int)
    -> Int
{
    var y = year
    if y >= 0 && y <= 99 { y += 1900 }
    // Fold the month index into the year, flooring.
    y += Int((Double(monthIndex) / 12).rounded(.down))
    let m = ((monthIndex % 12) + 12) % 12 + 1
    return (daysFromCivil(y, m, 1) + day - 1) * 86400 + hour * 3600 + minute * 60 + second
}

/// Days from 1970-01-01 to the given proleptic Gregorian date.
func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

func pad2(_ value: Int) -> String {
    let text = String(value)
    return text.count == 1 ? "0" + text : text
}
