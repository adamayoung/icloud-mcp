/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/recur_expansion.js and lib/ical/period.js.

/// A time or a period, which is what an RDATE or EXDATE value can be. ical.js keeps both in the
/// same lists and compares them with each other.
enum Moment {
    case time(WorkingTime)
    case period(start: WorkingTime, end: WorkingTime?, duration: ICalDuration?)

    init(_ value: ICalExtraDate) {
        switch value {
        case .time(let time):
            self = .time(WorkingTime(time))
        case .period(let period):
            self = .period(
                start: WorkingTime(period.start), end: period.end.map(WorkingTime.init),
                duration: period.duration)
        }
    }

    func clone() -> Moment {
        switch self {
        case .time(let time):
            .time(time.clone())
        case .period(let start, let end, let duration):
            .period(start: start.clone(), end: end?.clone(), duration: duration)
        }
    }

    /// `a.compare(b)` for any mix of `ICAL.Time` and `ICAL.Period`.
    func compare(_ other: Moment) throws -> Int {
        switch (self, other) {
        case (.time(let a), .time(let b)):
            return try a.compare(b)
        case (.time, .period):
            return try -1 * other.compare(self)
        case (.period(let start, let end, let duration), _):
            // Period#compare(dt)
            if try other.compare(.time(start)) < 0 {
                return 1
            }
            let periodEnd: WorkingTime
            if let end {
                periodEnd = end
            } else {
                periodEnd = start.clone()
                periodEnd.addDuration(duration ?? ICalDuration())
            }
            if try other.compare(.time(periodEnd)) > 0 {
                return -1
            }
            return 0
        }
    }

    /// RecurExpansion's `_compare_special`: a date-time against an all-day EXDATE compares by date.
    func compareSpecial(_ b: Moment) throws -> Int {
        switch (self, b) {
        case (.time(let a), .time(let other)):
            if !a.isDate && other.isDate {
                return try WorkingTime(year: a.year, month: a.month, day: a.day).compare(other)
            }
            return try a.compare(other)
        case (.period, .time(let other)) where other.isDate:
            // ical.js builds a time from the period's missing year, month and day, and every
            // comparison with the resulting NaN is false: the two count as equal.
            return 0
        default:
            return try compare(b)
        }
    }
}

/// Merges a series' RRULEs and RDATEs and drops its EXDATEs: a port of `ICAL.RecurExpansion`.
final class RecurExpansion {
    private(set) var complete = false
    private var ruleIterators: [RecurIterator] = []
    private var ruleDates: [Moment] = []
    private var exDates: [Moment] = []
    private var ruleDateInc = 0
    private var exDateInc = 0
    private var exDate: Moment?
    /// The next RDATE, and whether it is still the one at `ruleDateInc` (ical.js tests identity).
    private var ruleDate: Moment?
    private let dtstart: WorkingTime
    private var last: Moment

    init(event: ICalEventTimes, dtstart: WorkingTime) throws {
        self.dtstart = dtstart
        last = .time(dtstart.clone())

        let hasRDate = event.extraDates.isPresent
        let hasRRule = event.rules.isPresent
        if !hasRDate && !hasRRule && !event.recurrenceID.isPresent {
            ruleDate = last.clone()
            complete = true
            return
        }

        if hasRDate {
            ruleDates = try RecurExpansion.sortedDates(try event.extraDates.get() ?? [])

            if let first = ruleDates.first, try first.compare(.time(dtstart)) < 0 {
                ruleDateInc = 0
                last = first.clone()
            } else {
                ruleDateInc = try binsearchInsert(ruleDates, last) { try $0.compare($1) }
            }
            ruleDate = ruleDateInc < ruleDates.count ? ruleDates[ruleDateInc] : nil
        }

        if hasRRule {
            for rule in try event.rules.get() ?? [] {
                let iter = try RecurIterator(rule: rule, dtstart: dtstart)
                ruleIterators.append(iter)
                _ = try iter.next()
            }
        }

        if event.excludedDates.isPresent {
            exDates = try RecurExpansion.sortedDates(try event.excludedDates.get() ?? [])
            exDateInc = try binsearchInsert(exDates, last) { try $0.compareSpecial($1) }
            exDate = exDateInc < exDates.count ? exDates[exDateInc] : nil
        }
    }

    /// `_extractDates`: every value, inserted one by one into a sorted list.
    private static func sortedDates(_ values: [ICalExtraDate]) throws -> [Moment] {
        var result: [Moment] = []
        for value in values {
            let moment = Moment(value)
            let idx = try binsearchInsert(result, moment) { try $0.compare($1) }
            result.insert(moment, at: idx)
        }
        return result
    }

    /// The next occurrence: a time, or the period of an RDATE that has one.
    func next() throws -> Moment? {
        let maxTries = 500
        var currentTry = 0

        while true {
            if currentTry > maxTries {
                throw ICalRecurrenceError.invalidSeries(
                    "max tries have occurred, rule may be impossible to fulfill.")
            }
            currentTry += 1

            var next = ruleDate
            var nextIsRuleDate = true
            let iter = try nextRecurrenceIter()

            if next == nil && iter == nil {
                complete = true
                return nil
            }

            if let iter {
                var useIter = next == nil
                if let next, try next.compare(.time(iter.last)) > 0 {
                    useIter = true
                }
                if useIter {
                    next = .time(iter.last.clone())
                    nextIsRuleDate = false
                    _ = try iter.next()
                }
            }

            guard let next else {
                complete = true
                return nil
            }

            if nextIsRuleDate {
                ruleDateInc += 1
                ruleDate = ruleDateInc < ruleDates.count ? ruleDates[ruleDateInc] : nil
            }

            last = next

            if let exDate {
                let compare = try last.compareSpecial(exDate)

                if compare > 0 {
                    nextExDay()
                }

                // if the current rule is excluded skip it.
                if compare == 0 {
                    nextExDay()
                    continue
                }
            }

            return last
        }
    }

    private func nextExDay() {
        exDateInc += 1
        exDate = exDateInc < exDates.count ? exDates[exDateInc] : nil
    }

    /// The iterator whose next occurrence is earliest. Completed iterators are dropped the way
    /// ical.js drops them, which with several RRULEs can drop the wrong one or skip one.
    private func nextRecurrenceIter() throws -> RecurIterator? {
        if ruleIterators.isEmpty {
            return nil
        }

        var len = ruleIterators.count
        var iterIdx = 0
        var chosenIter: RecurIterator?

        while iterIdx < len {
            let iter = ruleIterators[iterIdx]
            let iterTime = iter.last

            if iter.completed {
                len -= 1
                if iterIdx != 0 {
                    iterIdx -= 1
                }
                ruleIterators.remove(at: iterIdx)
                iterIdx += 1
                continue
            }

            if let chosen = chosenIter {
                if try chosen.last.compare(iterTime) > 0 {
                    chosenIter = iter
                }
            } else {
                chosenIter = iter
            }
            iterIdx += 1
        }

        return chosenIter
    }
}
