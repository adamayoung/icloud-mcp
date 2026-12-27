/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/event.js.

/// A property that may be missing, or present but not parseable.
///
/// ical.js parses a value only when something reads it, so a bad DTEND on an override fails that
/// one occurrence and not the series. `unreadable` keeps that: the engine throws at the point
/// where ical.js would have read the value.
public enum ICalField<Value: Sendable>: Sendable {
    case absent
    case value(Value)
    case unreadable

    /// Wraps the parsing of a property that is present: `unreadable` if it throws.
    public init(parsing parse: () throws -> Value) {
        do {
            self = .value(try parse())
        } catch {
            self = .unreadable
        }
    }

    /// True when the property is in the component, readable or not.
    public var isPresent: Bool {
        if case .absent = self { return false }
        return true
    }

    func get() throws -> Value? {
        switch self {
        case .absent: return nil
        case .value(let value): return value
        case .unreadable: throw ICalRecurrenceError.invalidValue("a property could not be read")
        }
    }
}

/// A PERIOD value: a start with either an end or a duration.
public struct ICalPeriod: Sendable, Hashable {
    public var start: ICalTime
    public var end: ICalTime?
    public var duration: ICalDuration?

    public init(start: ICalTime, end: ICalTime) {
        self.start = start
        self.end = end
    }

    public init(start: ICalTime, duration: ICalDuration) {
        self.start = start
        self.duration = duration
    }

    /// Parses a PERIOD value in iCalendar form, `20261203T090000Z/PT1H` or `.../20261203T100000Z`,
    /// as ical.js does in lenient mode.
    public init(icalendar text: String, zone: ICalZone = .floating) throws {
        let parts = jsSplit(text, "/")
        guard parts.count > 1 else {
            throw ICalRecurrenceError.invalidValue("a period needs a \"/\"")
        }
        start = try ICalTime(icalendar: parts[0], zone: zone)
        let second = Array(parts[1].utf16)
        let p = 0x50 as UInt16
        if second.first == p || (second.count > 1 && second[1] == p) {
            duration = try ICalDuration(icalendar: parts[1])
        } else {
            end = try ICalTime(icalendar: parts[1], zone: zone)
        }
    }
}

/// One value of an RDATE or EXDATE property.
public enum ICalExtraDate: Sendable, Hashable {
    case time(ICalTime)
    case period(ICalPeriod)
}

/// The parts of a VEVENT that decide when it happens.
public struct ICalEventTimes: Sendable {
    /// DTSTART.
    public var start: ICalField<ICalTime>
    /// DTEND.
    public var end: ICalField<ICalTime>
    /// DURATION.
    public var duration: ICalField<ICalDuration>
    /// RECURRENCE-ID, on an override.
    public var recurrenceID: ICalField<ICalTime>
    /// True when RECURRENCE-ID has `RANGE=THISANDFUTURE`.
    public var modifiesFuture: Bool
    /// The first value of every RRULE property, in file order.
    public var rules: ICalField<[ICalRecurrenceRule]>
    /// Every value of every RDATE property, in file order.
    public var extraDates: ICalField<[ICalExtraDate]>
    /// Every value of every EXDATE property, in file order.
    public var excludedDates: ICalField<[ICalExtraDate]>

    public init(
        start: ICalField<ICalTime>,
        end: ICalField<ICalTime> = .absent,
        duration: ICalField<ICalDuration> = .absent,
        recurrenceID: ICalField<ICalTime> = .absent,
        modifiesFuture: Bool = false,
        rules: ICalField<[ICalRecurrenceRule]> = .absent,
        extraDates: ICalField<[ICalExtraDate]> = .absent,
        excludedDates: ICalField<[ICalExtraDate]> = .absent
    ) {
        self.start = start
        self.end = end
        self.duration = duration
        self.recurrenceID = recurrenceID
        self.modifiesFuture = modifiesFuture
        self.rules = rules
        self.extraDates = extraDates
        self.excludedDates = excludedDates
    }

    /// `ICAL.Event#isRecurring`: has an RRULE or an RDATE.
    public var isRecurring: Bool {
        rules.isPresent || extraDates.isPresent
    }

    /// `ICAL.Event#endDate`: DTEND; otherwise the start plus DURATION; otherwise the next day for
    /// a date and the start itself for a date-time.
    public func endDate() throws -> ICalTime {
        try workingEndDate().snapshot
    }

    func workingStart() throws -> WorkingTime? {
        try start.get().map(WorkingTime.init)
    }

    func requireStart() throws -> WorkingTime {
        guard let start = try workingStart() else {
            throw ICalRecurrenceError.invalidSeries("the event has no DTSTART")
        }
        return start
    }

    func workingEndDate() throws -> WorkingTime {
        if let end = try end.get() {
            return WorkingTime(end)
        }
        let duration = try duration.get()
        let endDate = try requireStart().clone()
        if let duration {
            endDate.addDuration(duration)
        } else if endDate.isDate {
            endDate.day += 1
        }
        return endDate
    }

    /// `ICAL.Event#duration`: DURATION, otherwise the time between the start and end instants.
    func eventDuration() throws -> ICalDuration {
        if let duration = try duration.get() {
            return duration
        }
        return try workingEndDate().subtractDateTz(try requireStart())
    }
}

/// One occurrence of a series, with the VEVENT that describes it.
public struct ICalOccurrence: Sendable, Hashable {
    /// The occurrence's original start in the series.
    public var recurrenceID: ICalTime
    /// The index of the override that replaces or reshapes this occurrence, in the order the
    /// overrides were related, or `nil` when the master describes it.
    public var override: Int?
    public var start: ICalTime
    public var end: ICalTime
}

/// A master event with its overrides: a port of the recurrence side of `ICAL.Event`.
public struct ICalSeries: Sendable {
    public let master: ICalEventTimes
    public private(set) var overrides: [ICalEventTimes] = []
    /// Override index by the text of its RECURRENCE-ID (`ICalTime.description`). A later override
    /// with the same text replaces an earlier one.
    private var exceptions: [String: Int] = [:]
    /// THISANDFUTURE overrides as (Unix time, key), sorted by time.
    private var rangeExceptions: [(time: Int, id: String)] = []

    public init(master: ICalEventTimes) {
        self.master = master
    }

    /// Attaches an override (a VEVENT with a RECURRENCE-ID and the master's UID).
    ///
    /// - Returns: Its index in `overrides`.
    /// - Throws: When the RECURRENCE-ID can't be read. The series stays as it was.
    @discardableResult
    public mutating func relate(override: ICalEventTimes) throws -> Int {
        if master.recurrenceID.isPresent {
            throw ICalRecurrenceError.invalidSeries("cannot relate exception to exceptions")
        }
        guard let recurrenceID = try override.recurrenceID.get() else {
            throw ICalRecurrenceError.invalidSeries("the override has no RECURRENCE-ID")
        }
        let working = WorkingTime(recurrenceID)
        let id = working.toString()
        let unixTime = override.modifiesFuture ? try working.toUnixTime() : 0

        let index = overrides.count
        overrides.append(override)
        exceptions[id] = index

        if override.modifiesFuture {
            let item = (time: unixTime, id: id)
            let idx = binsearchInsert(rangeExceptions, item) { a, b in
                a.time > b.time ? 1 : (b.time > a.time ? -1 : 0)
            }
            rangeExceptions.insert(item, at: idx)
        }
        return index
    }

    /// The index of the override whose RECURRENCE-ID reads exactly like this occurrence.
    public func override(at occurrence: ICalTime) -> Int? {
        exceptions[occurrence.description]
    }

    /// Starts listing the series' occurrences: RRULEs and RDATEs merged, EXDATEs dropped.
    /// Overrides are not applied here; pass each occurrence to `details(for:)`.
    ///
    /// A master without a DTSTART is expanded from the year 0, as ical.js does. The server refuses
    /// such a series before it gets here (`iteratorOf` in events.ts); the calendar module must too.
    public func iterator() throws -> ICalSeriesIterator {
        // Without a DTSTART ical.js starts the series from a default time in the year 0.
        let dtstart = try master.workingStart() ?? WorkingTime()
        return ICalSeriesIterator(try RecurExpansion(event: master, dtstart: dtstart))
    }

    private func findRangeException(_ time: WorkingTime) throws -> String? {
        if rangeExceptions.isEmpty {
            return nil
        }

        let utc = try time.toUnixTime()
        var idx = binsearchInsert(rangeExceptions, utc) { a, b in
            a > b.time ? 1 : (b.time > a ? -1 : 0)
        }

        idx -= 1

        // occurs before
        if idx < 0 {
            return nil
        }

        let rangeItem = rangeExceptions[idx]

        if utc < rangeItem.time {
            return nil
        }

        return rangeItem.id
    }

    /// Which VEVENT describes an occurrence, and when it starts and ends:
    /// `ICAL.Event#getOccurrenceDetails`.
    ///
    /// - Throws: When the VEVENT's own times can't be read. If `override(at:)` is not `nil` the
    ///   override is at fault and the rest of the series is still good.
    public func details(for occurrence: ICalTime) throws -> ICalOccurrence {
        let time = WorkingTime(occurrence)
        let id = time.toString()
        let utcId = try time.convertToZone(.utc).toString()

        if let index = exceptions[id] ?? exceptions[utcId] {
            let item = overrides[index]
            return ICalOccurrence(
                recurrenceID: occurrence, override: index, start: try item.requireStart().snapshot,
                end: try item.workingEndDate().snapshot)
        }

        if let rangeExceptionId = try findRangeException(time), let index = exceptions[rangeExceptionId] {
            let exception = overrides[index]

            guard let recurrenceID = try exception.recurrenceID.get() else {
                throw ICalRecurrenceError.invalidSeries("the override has no RECURRENCE-ID")
            }
            let original = WorkingTime(recurrenceID).clone()
            let newStart = try exception.requireStart().clone()

            // zones must be same otherwise subtract may be incorrect.
            original.zone = newStart.zone
            let startDiff = try newStart.subtractDate(original)

            let start = time.clone()
            start.zone = newStart.zone
            start.addDuration(startDiff)

            let end = start.clone()
            end.addDuration(try exception.eventDuration())

            return ICalOccurrence(
                recurrenceID: occurrence, override: index, start: start.snapshot, end: end.snapshot)
        }

        // no range exception found: the master describes it.
        let end = time.clone()
        end.addDuration(try master.eventDuration())
        return ICalOccurrence(recurrenceID: occurrence, override: nil, start: occurrence, end: end.snapshot)
    }
}

/// Lists a series' occurrences in order. Not `Sendable`: use one iterator from one task.
public final class ICalSeriesIterator {
    private let expansion: RecurExpansion

    init(_ expansion: RecurExpansion) {
        self.expansion = expansion
    }

    /// True once every rule and extra date has been listed.
    public var isComplete: Bool { expansion.complete }

    /// The next occurrence's original start, or `nil` at the end.
    ///
    /// - Throws: `ICalRecurrenceError.periodOccurrence` when the next occurrence comes from an
    ///   RDATE with a PERIOD value, which the server has never been able to show, and whatever a
    ///   rule throws while stepping.
    public func next() throws -> ICalTime? {
        switch try expansion.next() {
        case nil:
            return nil
        case .time(let time):
            return time.snapshot
        case .period:
            throw ICalRecurrenceError.periodOccurrence
        }
    }
}
