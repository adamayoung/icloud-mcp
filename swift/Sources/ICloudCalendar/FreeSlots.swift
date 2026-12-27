public import Foundation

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
