public import Foundation
public import ICloudCore

/// The hours of the day and the days of the week to look for free time in.
public struct WorkingHours: Sendable, Equatable {
    /// Minutes after midnight, local time.
    public var dayStart: Int
    /// Minutes after midnight, local time; 1440 means midnight at the end of the day.
    public var dayEnd: Int
    /// Days of the week to look in, 0 for Sunday to 6 for Saturday.
    public var days: Set<Int>

    public init(
        dayStart: Int,
        dayEnd: Int,
        days: Set<Int>
    ) {
        self.dayStart = dayStart
        self.dayEnd = dayEnd
        self.days = days
    }
}

/// A search for free time between busy intervals.
public struct FreeSlotQuery: Sendable, Equatable {
    public var range: Range<Date>
    /// The shortest slot worth returning.
    public var duration: Duration
    /// The IANA zone the working hours are in.
    public var timeZone: String
    public var workingHours: WorkingHours
    public var busy: [Range<Date>]
    public var limit: Int

    public init(
        range: Range<Date>,
        duration: Duration,
        timeZone: String,
        workingHours: WorkingHours,
        busy: [Range<Date>],
        limit: Int
    ) {
        self.range = range
        self.duration = duration
        self.timeZone = timeZone
        self.workingHours = workingHours
        self.busy = busy
        self.limit = limit
    }
}

/// Free time, earliest first.
public struct FreeSlots: Sendable, Equatable {
    public var slots: [Range<Date>]
    /// More slots exist than the limit allowed.
    public var truncated: Bool

    public init(
        slots: [Range<Date>],
        truncated: Bool
    ) {
        self.slots = slots
        self.truncated = truncated
    }
}

/// Finds free time between busy intervals, inside working hours.
public enum FreeSlotFinder {
    /// `"09:30"` gives 570. `"24:00"` is allowed as an end of day. Nil if malformed.
    public static func parseClockTime(_ value: String) -> Int? {
        let units = Array(value.utf8)
        guard units.count == 5, units[2] == UInt8(ascii: ":"),
            [0, 1, 3, 4].allSatisfy({ units[$0] >= 0x30 && units[$0] <= 0x39 })
        else { return nil }
        let hours = Int(units[0] - 0x30) * 10 + Int(units[1] - 0x30)
        let minutes = Int(units[3] - 0x30) * 10 + Int(units[4] - 0x30)
        guard (hours <= 23 && minutes <= 59) || (hours == 24 && minutes == 0) else { return nil }
        return hours * 60 + minutes
    }

    /// Sorts and merges overlapping or touching intervals, and drops empty ones.
    static func merge(_ intervals: [Range<Int>]) -> [Range<Int>] {
        var merged: [Range<Int>] = []
        // A stable sort, as JavaScript's is.
        let sorted = intervals.filter { !$0.isEmpty }.enumerated()
            .sorted { ($0.element.lowerBound, $0.offset) < ($1.element.lowerBound, $1.offset) }
            .map(\.element)
        for interval in sorted {
            if let last = merged.last, interval.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, interval.upperBound)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// The working-hours windows inside the range, one for each chosen day, in `timeZone`.
    static func workingWindows(
        from rangeStart: Int,
        to rangeEnd: Int,
        timeZone: String,
        hours: WorkingHours
    ) throws -> [Range<Int>] {
        let first = try ZoneClock.wallClock(at: rangeStart, in: timeZone)
        var windows: [Range<Int>] = []
        // Walk calendar days in the zone; a date in UTC only steps days and gives the weekday.
        var offset = 0
        while true {
            let dayStartUTC = ZoneClock.utcMilliseconds(
                WallClock(year: first.year, month: first.month, day: first.day + offset))
            offset += 1
            let day = try ZoneClock.wallClock(at: dayStartUTC, in: "UTC")
            func at(_ minutes: Int) throws -> Int {
                try ZoneClock.epoch(
                    of: WallClock(
                        year: day.year, month: day.month, day: day.day, hour: minutes / 60,
                        minute: minutes % 60),
                    in: timeZone)
            }
            if try at(0) >= rangeEnd { break }
            // 1970-01-01 was a Thursday.
            let days = dayStartUTC / 86_400_000
            let weekday = ((days % 7) + 11) % 7
            guard hours.days.contains(weekday) else { continue }
            let start = max(try at(hours.dayStart), rangeStart)
            let end = min(try at(hours.dayEnd), rangeEnd)
            if end > start { windows.append(start..<end) }
        }
        return windows
    }

    /// Free gaps of at least the query's duration inside working hours, with busy time removed.
    /// Each slot is the whole gap, not cut into pieces, so callers can see how much room there is.
    /// Throws ``ICloudError/refused(_:)`` for a time zone the system does not know.
    public static func find(_ query: FreeSlotQuery) throws(ICloudError) -> FreeSlots {
        let rangeStart = EventReader.milliseconds(query.range.lowerBound)
        let rangeEnd = EventReader.milliseconds(query.range.upperBound)
        let duration =
            Int(query.duration.components.seconds) * 1000
            + Int(query.duration.components.attoseconds / 1_000_000_000_000_000)
        let busy = merge(
            query.busy.map {
                EventReader.milliseconds($0.lowerBound)..<EventReader.milliseconds($0.upperBound)
            })
        let windows: [Range<Int>]
        do {
            windows = try workingWindows(
                from: rangeStart, to: rangeEnd, timeZone: query.timeZone, hours: query.workingHours)
        } catch {
            throw .refused("Unknown time zone: \(query.timeZone)")
        }
        var slots: [Range<Int>] = []
        func result(_ truncated: Bool) -> FreeSlots {
            FreeSlots(
                slots: slots.prefix(query.limit).map {
                    EventReader.date($0.lowerBound)..<EventReader.date($0.upperBound)
                },
                truncated: truncated)
        }
        for window in windows {
            var cursor = window.lowerBound
            for block in busy {
                if block.upperBound <= cursor { continue }
                if block.lowerBound >= window.upperBound { break }
                if block.lowerBound - cursor >= duration { slots.append(cursor..<block.lowerBound) }
                cursor = max(cursor, block.upperBound)
            }
            if window.upperBound - cursor >= duration { slots.append(cursor..<window.upperBound) }
            if slots.count > query.limit { return result(true) }
        }
        return result(false)
    }
}
