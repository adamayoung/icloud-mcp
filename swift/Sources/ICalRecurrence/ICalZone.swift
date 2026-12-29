/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/timezone.js and lib/ical/timezone_service.js.

import Foundation
import Synchronization

/// The zone a time is read in, as ical.js sees it.
public enum ICalZone: Sendable, Hashable {
    /// No zone: a floating time, a date, or a TZID the file has no VTIMEZONE for. ical.js reads
    /// these as if they were UTC; the calendar layer resolves the TZID with the system's zone data.
    case floating
    case utc
    /// A zone defined by a VTIMEZONE in the same file. Two values are equal when they are the same
    /// object, as in ical.js.
    case defined(ICalTimeZone)

    /// What ical.js gives a DATE-TIME without `Z`: the file's VTIMEZONE for that TZID when there is
    /// one, UTC for the names `UTC`, `GMT` and `Z`, otherwise floating.
    ///
    /// - Parameters:
    ///   - tzid: The property's TZID parameter, if any.
    ///   - definitions: The file's VTIMEZONEs. Build each once per file so its changes are cached.
    ///   - insideObservance: True for a property of a STANDARD or DAYLIGHT component, whose times
    ///     are always local.
    public static func resolve(
        tzid: String?, definitions: [ICalTimeZone], insideObservance: Bool = false
    ) -> ICalZone {
        if insideObservance { return .floating }
        guard let tzid, !tzid.isEmpty else { return .floating }
        if let zone = definitions.first(where: { $0.tzid == tzid }) {
            return .defined(zone)
        }
        if tzid == "UTC" || tzid == "GMT" || tzid == "Z" { return .utc }
        return .floating
    }

    /// `ICAL.Timezone#tzid`.
    public var tzid: String {
        switch self {
        case .floating: "floating"
        case .utc: "UTC"
        case .defined(let zone): zone.tzid
        }
    }

    /// `ICAL.Timezone.convert_time`.
    static func convertTime(_ tt: WorkingTime, from fromZone: ICalZone, to toZone: ICalZone) throws {
        if tt.isDate || fromZone.tzid == toZone.tzid || fromZone == .floating || toZone == .floating {
            tt.zone = toZone
            return
        }
        var utcOffset = try fromZone.utcOffset(tt)
        tt.adjust(0, 0, 0, -utcOffset)
        utcOffset = try toZone.utcOffset(tt)
        tt.adjust(0, 0, 0, utcOffset)
    }

    func utcOffset(_ tt: WorkingTime) throws -> Int {
        switch self {
        case .floating, .utc: 0
        case .defined(let zone): try zone.utcOffset(tt)
        }
    }
}

/// One STANDARD or DAYLIGHT part of a VTIMEZONE.
public struct ICalObservance: Sendable, Hashable {
    /// True for DAYLIGHT.
    public var isDaylight: Bool
    /// DTSTART. Local time, or UTC when written with `Z`.
    public var start: ICalTime
    /// TZOFFSETFROM in seconds.
    public var offsetFrom: Int
    /// TZOFFSETTO in seconds.
    public var offsetTo: Int
    /// The first RRULE, if any. ical.js ignores the others.
    public var rule: ICalRecurrenceRule?
    /// The first value of each RDATE property.
    public var extraDates: [ICalTime]

    public init(
        isDaylight: Bool, start: ICalTime, offsetFrom: Int, offsetTo: Int,
        rule: ICalRecurrenceRule? = nil, extraDates: [ICalTime] = []
    ) {
        self.isDaylight = isDaylight
        self.start = start
        self.offsetFrom = offsetFrom
        self.offsetTo = offsetTo
        self.rule = rule
        self.extraDates = extraDates
    }

    /// Parses a UTC-OFFSET value (`+0100`, `-0500`, `-050000`) to seconds the way ical.js does for
    /// zones: any sign but `+` is negative, and seconds are dropped.
    public static func offsetSeconds(icalendar text: String) throws -> Int {
        let chars = Array(text.utf16)
        func slice(_ from: Int, _ to: Int) -> String {
            let lower = min(from, chars.count)
            let upper = min(to, chars.count)
            return String(decoding: chars[lower..<max(lower, upper)], as: UTF16.self)
        }
        // design.value['utc-offset'].fromICAL, then UtcOffset.fromString.
        let jcal: String =
            chars.count < 6
            ? slice(0, 3) + ":" + slice(3, 5)
            : slice(0, 3) + ":" + slice(3, 5) + ":" + slice(5, 7)
        let j = Array(jcal.utf16)
        func jslice(_ from: Int, _ to: Int) -> String {
            let lower = min(from, j.count)
            let upper = min(to, j.count)
            return String(decoding: j[lower..<max(lower, upper)], as: UTF16.self)
        }
        let factor = j.first == 0x2B ? 1 : -1
        let hours = try strictParseInt(jslice(1, 3))
        let minutes = try strictParseInt(jslice(4, 6))
        return factor * (hours * 3600 + minutes * 60)
    }
}

/// A zone defined by a VTIMEZONE: a port of `ICAL.Timezone`.
///
/// Build one per VTIMEZONE per file and share it, because the list of offset changes is worked out
/// on first use and kept.
public final class ICalTimeZone: Sendable, Hashable {
    public let tzid: String
    /// Every subcomponent that has DTSTART, TZOFFSETFROM and TZOFFSETTO, in file order.
    public let observances: [ICalObservance]

    struct Change {
        var fields = WorkingTime.Fields()
        var utcOffset = 0
        var prevUtcOffset = 0
        var isDaylight = false
    }

    private struct State {
        var changes: [Change] = []
        var expandedUntilYear = 0
        /// Each observance's rule after ical.js has moved a UTC UNTIL to local time.
        var rules: [ICalRecurrenceRule?]
    }

    private let state: Mutex<State>

    /// Extra years of changes worked out beyond the year asked for.
    static let extraCoverage = 5
    /// ical.js never expands to less than the current year plus the extra coverage.
    static let minimumExpansionYear: Int = Calendar(identifier: .gregorian)
        .component(.year, from: Date())
    /// A guard of this port: the most changes one rule may produce in a single expansion.
    static let maxChangesPerRule = 200_000

    /// True when one of the VTIMEZONE's parts couldn't be read. ical.js then throws whenever a
    /// time in the zone is compared or converted, and so does this.
    public let isUnreadable: Bool

    public init(tzid: String, observances: [ICalObservance]) {
        self.tzid = tzid
        self.observances = observances
        self.isUnreadable = false
        self.state = Mutex(State(rules: observances.map(\.rule)))
    }

    /// A VTIMEZONE with a part that can't be read.
    public init(unreadableWithTZID tzid: String) {
        self.tzid = tzid
        self.observances = []
        self.isUnreadable = true
        self.state = Mutex(State(rules: []))
    }

    public static func == (lhs: ICalTimeZone, rhs: ICalTimeZone) -> Bool {
        lhs === rhs
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    /// The offset from UTC, in seconds, at a wall-clock time in this zone.
    func utcOffset(_ tt: WorkingTime) throws -> Int {
        if isUnreadable {
            throw ICalRecurrenceError.invalidValue("the VTIMEZONE \(tzid) could not be read")
        }
        let changes = try ensureCoverage(tt.year)
        if changes.isEmpty {
            return 0
        }

        var ttChange = WorkingTime.Fields()
        ttChange.year = tt.year
        ttChange.month = tt.month
        ttChange.day = tt.day
        ttChange.hour = tt.hour
        ttChange.minute = tt.minute
        ttChange.second = tt.second

        var changeNum = ICalTimeZone.findNearbyChange(changes, ttChange)
        var changeNumToUse = -1
        var step = 1

        while true {
            var change = changes[changeNum]
            if change.utcOffset < change.prevUtcOffset {
                WorkingTime.adjust(&change.fields, 0, 0, 0, change.utcOffset)
            } else {
                WorkingTime.adjust(&change.fields, 0, 0, 0, change.prevUtcOffset)
            }

            let cmp = ICalTimeZone.compareChange(ttChange, change.fields)

            if cmp >= 0 {
                changeNumToUse = changeNum
            } else {
                step = -1
            }

            if step == -1 && changeNumToUse != -1 {
                break
            }

            changeNum += step

            if changeNum < 0 {
                return 0
            }

            if changeNum >= changes.count {
                break
            }
        }

        var zoneChange = changes[changeNumToUse]
        let utcOffsetChange = zoneChange.utcOffset - zoneChange.prevUtcOffset

        if utcOffsetChange < 0 && changeNumToUse > 0 {
            var tmpChange = zoneChange
            WorkingTime.adjust(&tmpChange.fields, 0, 0, 0, tmpChange.prevUtcOffset)

            if ICalTimeZone.compareChange(ttChange, tmpChange.fields) < 0 {
                let prevZoneChange = changes[changeNumToUse - 1]
                let wantDaylight = false

                if zoneChange.isDaylight != wantDaylight && prevZoneChange.isDaylight == wantDaylight {
                    zoneChange = prevZoneChange
                }
            }
        }

        return zoneChange.utcOffset
    }

    private static func compareChange(_ a: WorkingTime.Fields, _ b: WorkingTime.Fields) -> Int {
        if a.year < b.year { return -1 } else if a.year > b.year { return 1 }
        if a.month < b.month { return -1 } else if a.month > b.month { return 1 }
        if a.day < b.day { return -1 } else if a.day > b.day { return 1 }
        if a.hour < b.hour { return -1 } else if a.hour > b.hour { return 1 }
        if a.minute < b.minute { return -1 } else if a.minute > b.minute { return 1 }
        if a.second < b.second { return -1 } else if a.second > b.second { return 1 }
        return 0
    }

    private static func findNearbyChange(_ changes: [Change], _ change: WorkingTime.Fields) -> Int {
        let idx = binsearchInsert(changes, change) { compareChange($0, $1.fields) }
        if idx >= changes.count {
            return changes.count - 1
        }
        return idx
    }

    private func ensureCoverage(_ aYear: Int) throws -> [Change] {
        try state.withLock { state in
            var changesEndYear = aYear
            if changesEndYear < ICalTimeZone.minimumExpansionYear {
                changesEndYear = ICalTimeZone.minimumExpansionYear
            }
            changesEndYear += ICalTimeZone.extraCoverage

            if state.changes.isEmpty || state.expandedUntilYear < aYear {
                // As in ical.js, a second expansion adds every change again without clearing the
                // list. Duplicates sort next to each other and give the same offset.
                for index in observances.indices {
                    try expand(index, changesEndYear, &state)
                }
                state.changes = stableSorted(state.changes) {
                    ICalTimeZone.compareChange($0.fields, $1.fields)
                }
                state.expandedUntilYear = changesEndYear
            }
            return state.changes
        }
    }

    private func expand(_ index: Int, _ aYear: Int, _ state: inout State) throws {
        let observance = observances[index]
        let dtstart = observance.start

        func initChange() -> Change {
            var change = Change()
            change.isDaylight = observance.isDaylight
            change.utcOffset = observance.offsetTo
            change.prevUtcOffset = observance.offsetFrom
            return change
        }

        if observance.rule == nil && observance.extraDates.isEmpty {
            var change = initChange()
            change.fields.year = dtstart.year
            change.fields.month = dtstart.month
            change.fields.day = dtstart.day
            change.fields.hour = dtstart.hour
            change.fields.minute = dtstart.minute
            change.fields.second = dtstart.second
            WorkingTime.adjust(&change.fields, 0, 0, 0, -change.prevUtcOffset)
            state.changes.append(change)
            return
        }

        for time in observance.extraDates {
            var change = initChange()
            change.fields.year = time.year
            change.fields.month = time.month
            change.fields.day = time.day

            if time.isDate {
                change.fields.hour = dtstart.hour
                change.fields.minute = dtstart.minute
                change.fields.second = dtstart.second
                if dtstart.zone != .utc {
                    WorkingTime.adjust(&change.fields, 0, 0, 0, -change.prevUtcOffset)
                }
            } else {
                change.fields.hour = time.hour
                change.fields.minute = time.minute
                change.fields.second = time.second
                if time.zone != .utc {
                    WorkingTime.adjust(&change.fields, 0, 0, 0, -change.prevUtcOffset)
                }
            }
            state.changes.append(change)
        }

        if var rrule = state.rules[index] {
            if let until = rrule.until, until.zone == .utc {
                let local = WorkingTime(until)
                local.adjust(0, 0, 0, observance.offsetFrom)
                local.zone = .floating
                rrule.until = local.snapshot
                state.rules[index] = rrule
            }

            let iterator = try RecurIterator(rule: rrule, dtstart: WorkingTime(dtstart))
            var produced = 0
            while let occ = try iterator.next() {
                var change = initChange()
                if occ.year > aYear {
                    break
                }
                produced += 1
                if produced > ICalTimeZone.maxChangesPerRule {
                    throw ICalRecurrenceError.timeZoneTooLarge
                }

                change.fields.year = occ.year
                change.fields.month = occ.month
                change.fields.day = occ.day
                change.fields.hour = occ.hour
                change.fields.minute = occ.minute
                change.fields.second = occ.second
                change.fields.isDate = occ.isDate
                WorkingTime.adjust(&change.fields, 0, 0, 0, -change.prevUtcOffset)
                state.changes.append(change)
            }
        }
    }
}

/// ical.js's `binsearchInsert`: where to insert `seekVal` into a sorted list.
func binsearchInsert<Element, Seek>(
    _ list: [Element], _ seekVal: Seek, _ cmpfunc: (Seek, Element) throws -> Int
) rethrows -> Int {
    if list.isEmpty {
        return 0
    }

    var low = 0
    var high = list.count - 1
    var mid = 0
    var cmpval = 0

    while low <= high {
        mid = low + (high - low) / 2
        cmpval = try cmpfunc(seekVal, list[mid])

        if cmpval < 0 {
            high = mid - 1
        } else if cmpval > 0 {
            low = mid + 1
        } else {
            break
        }
    }

    if cmpval < 0 {
        return mid
    } else if cmpval > 0 {
        return mid + 1
    } else {
        return mid
    }
}

/// A stable sort with a JavaScript-style comparator, as `Array.prototype.sort` is.
func stableSorted<Element>(_ list: [Element], _ compare: (Element, Element) -> Int) -> [Element] {
    list.enumerated().sorted { a, b in
        let order = compare(a.element, b.element)
        return order != 0 ? order < 0 : a.offset < b.offset
    }.map(\.element)
}
