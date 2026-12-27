/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// Ported from ical.js 2.2.1, lib/ical/recur_iterator.js.

/// Steps through the occurrences of one rule: a line-for-line port of `ICAL.RecurIterator`.
///
/// The port keeps ical.js's behaviour where it departs from RFC 5545, so that the Swift server
/// lists the same occurrences as the TypeScript one. `swift/docs/recurrence-parity.md` lists the known
/// departures. Don't "fix" one here without updating that list and the parity fixtures.
final class RecurIterator {
    private enum Expand {
        static let contract = 1
        static let expand = 2
        static let illegal = 3
    }

    private static let indexMap: [String: Int] = [
        "BYSECOND": 0,
        "BYMINUTE": 1,
        "BYHOUR": 2,
        "BYDAY": 3,
        "BYMONTHDAY": 4,
        "BYYEARDAY": 5,
        "BYWEEKNO": 6,
        "BYMONTH": 7,
        "BYSETPOS": 8,
    ]

    private static let expandMap: [ICalRecurrenceRule.Frequency: [Int]] = [
        .secondly: [1, 1, 1, 1, 1, 1, 1, 1],
        .minutely: [2, 1, 1, 1, 1, 1, 1, 1],
        .hourly: [2, 2, 1, 1, 1, 1, 1, 1],
        .daily: [2, 2, 2, 1, 1, 1, 1, 1],
        .weekly: [2, 2, 2, 2, 3, 3, 1, 1],
        .monthly: [2, 2, 2, 2, 2, 3, 3, 1],
        .yearly: [2, 2, 2, 2, 2, 2, 2, 2],
    ]

    /// Thrown inside `init` when the rule can never occur. The iterator is then empty.
    private struct InvalidRecurrenceRuleError: Error {}

    private enum Unit {
        case second, minute, hour, monthday
    }

    private(set) var completed = false
    let rule: ICalRecurrenceRule
    let dtstart: WorkingTime
    /// The last occurrence. `next()` returns this same object and later calls change it.
    private(set) var last: WorkingTime
    private var occurrenceNumber = 0
    private var byIndices: [String: Int] = [
        "BYSECOND": 0,
        "BYMINUTE": 0,
        "BYHOUR": 0,
        "BYDAY": 0,
        "BYMONTH": 0,
        "BYWEEKNO": 0,
        "BYMONTHDAY": 0,
    ]
    /// A working copy of the rule's numeric BY parts, which the iterator fills in and rewrites.
    private var byData: [String: [Int]] = [:]
    /// The working copy of BYDAY, sorted by weekday.
    private var byDay: [String]?
    private var days: [Int] = []
    private var daysIndex = 0

    /// How many candidates may be tried for one occurrence before the rule is taken to have no
    /// more, and how many in the iterator's whole life. ical.js itself has no such limit and never
    /// returns for a rule like `FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30`; the TypeScript server adds
    /// these limits in `src/tools/calendar/recurrenceLimit.ts`, and this matches it step for step.
    static let maxStepsPerOccurrence = 50_000
    static let maxSteps = 250_000
    private var stepsSinceLast = 0
    private var stepsTotal = 0

    /// Thrown when a limit above is passed. `next()` turns it into the end of the rule.
    private struct RuleExhaustedError: Error {}

    init(rule: ICalRecurrenceRule, dtstart: WorkingTime) throws {
        self.rule = rule
        self.dtstart = dtstart
        self.last = dtstart.clone()

        for name in rule.partNames {
            if let numbers = rule.numbers(name) { byData[name] = numbers }
        }
        byDay = rule.days

        do {
            try initialize()
        } catch is InvalidRecurrenceRuleError {
            // Init may error if there are no possible recurrence instances from the rule, but we
            // don't want to bubble this error up. Instead, we create an empty iterator.
            completed = true
        }
    }

    private func hasWorkingPart(_ name: String) -> Bool {
        name == "BYDAY" ? byDay != nil : byData[name] != nil
    }

    private func initialize() throws {
        guard let freq = rule.frequency else {
            // ical.js fails on a lookup by the missing frequency.
            throw ICalRecurrenceError.invalidRule("the rule has no FREQ")
        }

        if byDay != nil {
            // libical does this earlier when the rule is loaded, but we postpone to now so we can
            // preserve the original order.
            sortByDayRules()
        }

        // The BYYEARDAY may only appear with BYDAY
        if hasWorkingPart("BYYEARDAY") {
            if hasWorkingPart("BYMONTH") || hasWorkingPart("BYWEEKNO") || hasWorkingPart("BYMONTHDAY") {
                throw ICalRecurrenceError.invalidRule("Invalid BYYEARDAY rule")
            }
        }

        // BYWEEKNO and BYMONTHDAY rule parts may not both appear
        if hasWorkingPart("BYWEEKNO") && hasWorkingPart("BYMONTHDAY") {
            throw ICalRecurrenceError.invalidRule("BYWEEKNO does not fit to BYMONTHDAY")
        }

        // For MONTHLY recurrences (FREQ=MONTHLY) neither BYYEARDAY nor BYWEEKNO may appear.
        if freq == .monthly && (hasWorkingPart("BYYEARDAY") || hasWorkingPart("BYWEEKNO")) {
            throw ICalRecurrenceError.invalidRule(
                "For MONTHLY recurrences neither BYYEARDAY nor BYWEEKNO may appear")
        }

        // For WEEKLY recurrences (FREQ=WEEKLY) neither BYMONTHDAY nor BYYEARDAY may appear.
        if freq == .weekly && (hasWorkingPart("BYYEARDAY") || hasWorkingPart("BYMONTHDAY")) {
            throw ICalRecurrenceError.invalidRule(
                "For WEEKLY recurrences neither BYMONTHDAY nor BYYEARDAY may appear")
        }

        // BYYEARDAY may only appear in YEARLY rules
        if freq != .yearly && hasWorkingPart("BYYEARDAY") {
            throw ICalRecurrenceError.invalidRule("BYYEARDAY may only appear in YEARLY rules")
        }

        last.second = setupDefaults("BYSECOND", .secondly, dtstart.second)
        last.minute = setupDefaults("BYMINUTE", .minutely, dtstart.minute)
        last.hour = setupDefaults("BYHOUR", .hourly, dtstart.hour)
        last.day = setupDefaults("BYMONTHDAY", .daily, dtstart.day)
        last.month = setupDefaults("BYMONTH", .monthly, dtstart.month)

        if freq == .weekly {
            if let byDay {
                let (_, dow) = ruleDayOfWeek(byDay[0], rule.weekStart)
                let wkdy = dow - last.dayOfWeek(rule.weekStart)
                if (last.dayOfWeek(rule.weekStart) < dow && wkdy >= 0) || wkdy < 0 {
                    // Initial time is after first day of BYDAY data
                    last.day += wkdy
                }
            } else {
                let dayName = ICalRecurrenceRule.numericDayToIcalDay(dtstart.dayOfWeek())
                byDay = [dayName]
            }
        }

        if freq == .yearly {
            // Some yearly recurrence rules may be specific enough to not actually occur on a
            // yearly basis, e.g. the 29th day of February or the fifth Monday of a given month.
            // The standard isn't clear on the intended behavior in these cases, but `libical` at
            // least will iterate until it finds a matching year.
            // CAREFUL: Some rules may specify an occurrence that can never happen, e.g. the first
            // Monday of April so long as it falls on the 15th through the 21st. Detecting these is
            // non-trivial, so ensure that we stop iterating at some point.
            let untilYear = rule.until?.year ?? 20000
            while last.year <= untilYear {
                try expandYearDays(last.year)
                if !days.isEmpty {
                    break
                }
                incrementYear(rule.interval)
            }

            if days.isEmpty {
                throw InvalidRecurrenceRuleError()
            }

            // If there's no occurrence in this year, try the following years. This would only
            // happen looking for day 366 or -366.
            if try nextByYearDay() == 0 && nextYear() == 0 && nextYear() == 0 && nextYear() == 0 {
                // This should not be possible, but just in case it is, stop.
                throw InvalidRecurrenceRuleError()
            }
        }

        if freq == .monthly {
            if rule.has("BYDAY"), let byDay {
                var tempLast: WorkingTime?
                let initLast = last.clone()
                var daysInMonth = WorkingTime.daysInMonth(last.month, last.year)

                // Check every weekday in BYDAY with relative dow and pos.
                for bydow in byDay {
                    last = initLast.clone()
                    let (pos, dow) = ruleDayOfWeek(bydow)
                    var dayOfMonth = last.nthWeekDay(dow, pos)

                    // If |pos| >= 6, the byday is invalid for a monthly rule.
                    if pos >= 6 || pos <= -6 {
                        throw ICalRecurrenceError.invalidRule("Malformed values in BYDAY part")
                    }

                    // If a Byday with pos=+/-5 is not in the current month it must be searched in
                    // the next months.
                    if dayOfMonth > daysInMonth || dayOfMonth <= 0 {
                        // Skip if we have already found a "last" in this month.
                        if let tempLast, tempLast.month == initLast.month {
                            continue
                        }
                        while dayOfMonth > daysInMonth || dayOfMonth <= 0 {
                            incrementMonth()
                            daysInMonth = WorkingTime.daysInMonth(last.month, last.year)
                            dayOfMonth = last.nthWeekDay(dow, pos)
                        }
                    }

                    last.day = dayOfMonth
                    if let current = tempLast {
                        if try last.compare(current) < 0 {
                            tempLast = last.clone()
                        }
                    } else {
                        tempLast = last.clone()
                    }
                }
                guard let tempLast else {
                    throw ICalRecurrenceError.invalidRule("Malformed values in BYDAY part")
                }
                last = tempLast.clone()

                // XXX: This feels like a hack, but we need to initialize the BYMONTHDAY case
                //      correctly and byDayAndMonthDay handles this case. It accepts a special flag
                //      which will avoid incrementing the initial value without the flag days that
                //      match the start time would be missed.
                if rule.has("BYMONTHDAY") {
                    _ = try byDayAndMonthDay(true)
                }

                if last.day > daysInMonth || last.day == 0 {
                    throw ICalRecurrenceError.invalidRule("Malformed values in BYDAY part")
                }
            } else if rule.has("BYMONTHDAY") {
                // Change the day value so that normalisation won't change the month.
                last.day = 1

                // Get a sorted list of days in the starting month that match the rule.
                let normalized = normalizeByMonthDayRules(
                    last.year, last.month, rule.numbers("BYMONTHDAY") ?? []
                ).filter { $0 >= last.day }

                if let first = normalized.first {
                    // There's at least one valid day, use it.
                    last.day = first
                    byData["BYMONTHDAY"] = normalized
                } else {
                    // There's no occurrence in this month, find the next valid month. The longest
                    // possible sequence of skipped months is February-April-June, so we might need
                    // to call next_month up to three times.
                    if try nextMonth() == 0 && nextMonth() == 0 && nextMonth() == 0 {
                        throw InvalidRecurrenceRuleError()
                    }
                }
            }
        }
    }

    /// The next occurrence, or `nil` when there are no more. The returned object is `last`, which
    /// the following call changes.
    func next(_ again: Bool = false) throws -> WorkingTime? {
        do {
            let time = try uncheckedNext(again)
            stepsSinceLast = 0
            return time
        } catch is RuleExhaustedError {
            completed = true
            return nil
        }
    }

    private func uncheckedNext(_ again: Bool) throws -> WorkingTime? {
        let before = last.clone()

        if let count = rule.count, count != 0, occurrenceNumber >= count {
            completed = true
        } else if let until = rule.until, try last.compare(WorkingTime(until)) > 0 {
            completed = true
        }

        if completed {
            return nil
        }

        if occurrenceNumber == 0, try last.compare(dtstart) >= 0 {
            // First of all, give the instance that was initialized
            occurrenceNumber += 1
            return last
        }

        guard let freq = rule.frequency else { return nil }

        var valid: Int
        var invalidCount = 0
        repeat {
            valid = 1

            switch freq {
            case .secondly:
                _ = nextSecond()
            case .minutely:
                _ = nextMinute()
            case .hourly:
                _ = nextHour()
            case .daily:
                _ = nextDay()
            case .weekly:
                _ = nextWeek()
            case .monthly:
                valid = try nextMonth()
                if valid != 0 {
                    invalidCount = 0
                } else {
                    invalidCount += 1
                    if invalidCount == 336 {
                        // We've been through all 91 month variations and not found a recurrence.
                        // Stop. (12 months and 29-day February × 7 starting days.)
                        completed = true
                        return nil
                    }
                }
            case .yearly:
                valid = try nextYear()
                if valid != 0 {
                    invalidCount = 0
                } else {
                    invalidCount += 1
                    if invalidCount == 28 {
                        // We've been through all 14 year variations and not found a recurrence.
                        // Stop. (365-day and 366-day years × 7 starting days.)
                        completed = true
                        return nil
                    }
                }
            }
        } while try !checkContractingRules() || last.compare(dtstart) < 0 || valid == 0

        if try last.compare(before) == 0 {
            if again {
                throw ICalRecurrenceError.invalidRule(
                    "Same occurrence found twice, protecting you from death by recursion")
            }
            _ = try next(true)
        }

        if let until = rule.until, try last.compare(WorkingTime(until)) > 0 {
            completed = true
            return nil
        } else {
            occurrenceNumber += 1
            return last
        }
    }

    private func nextSecond() -> Int {
        nextGeneric("BYSECOND", .secondly, .second, .minute, previous: nil)
    }

    private func incrementSecond(_ inc: Int) {
        incrementGeneric(inc, .second, 60, .minute)
    }

    private func nextMinute() -> Int {
        nextGeneric("BYMINUTE", .minutely, .minute, .hour, previous: nextSecond)
    }

    private func incrementMinute(_ inc: Int) {
        incrementGeneric(inc, .minute, 60, .hour)
    }

    private func nextHour() -> Int {
        nextGeneric("BYHOUR", .hourly, .hour, .monthday, previous: nextMinute)
    }

    private func incrementHour(_ inc: Int) {
        incrementGeneric(inc, .hour, 24, .monthday)
    }

    private func nextDay() -> Int {
        let thisFreq = rule.frequency == .daily

        if nextHour() == 0 {
            return 0
        }

        if thisFreq {
            incrementMonthday(rule.interval)
        } else {
            incrementMonthday(1)
        }

        return 0
    }

    private func nextWeek() -> Int {
        var endOfData = 0

        if nextWeekdayByWeek() == 0 {
            return endOfData
        }

        if rule.has("BYWEEKNO"), let weeks = byData["BYWEEKNO"] {
            byIndices["BYWEEKNO", default: 0] += 1

            if byIndices["BYWEEKNO"] == weeks.count {
                byIndices["BYWEEKNO"] = 0
                endOfData = 1
            }

            // HACK should be first month of the year
            last.month = 1
            last.day = 1

            let weekNo = weeks[byIndices["BYWEEKNO", default: 0]]

            last.day += 7 * weekNo

            if endOfData != 0 {
                incrementYear(1)
            }
        } else {
            // Jump to the next week
            incrementMonthday(7 * rule.interval)
        }

        return endOfData
    }

    /// Turns BYMONTHDAY values (which may be negative) into the sorted days of one month.
    private func normalizeByMonthDayRules(_ year: Int, _ month: Int, _ rules: [Int]) -> [Int] {
        let daysInMonth = WorkingTime.daysInMonth(month, year)
        var newRules: [Int] = []

        for var rule in rules {
            // if this rule falls outside of given month discard it.
            if abs(rule) > daysInMonth {
                continue
            }

            // negative case
            if rule < 0 {
                // we add (not subtract it is a negative number) one from the rule because 1 ===
                // last day of month
                rule = daysInMonth + (rule + 1)
            } else if rule == 0 {
                // skip zero: it is invalid.
                continue
            }

            // only add unique items...
            if !newRules.contains(rule) {
                newRules.append(rule)
            }
        }

        // unique and sort
        return newRules.sorted()
    }

    private func byDayAndMonthDay(_ isInit: Bool = false) throws -> Int {
        var byMonthDay: [Int] = []
        let byDay = self.byDay ?? []

        var date: Int
        var dateIdx = 0
        var dateLen = 0
        let dayLen = byDay.count

        // we are not valid by default
        var dataIsValid = 0

        var daysInMonth = 0
        // we need a copy of this, because a DateTime gets normalized automatically if the day is
        // out of range. At some points we set the last day to 0 to start counting.
        var lastDay = last.day

        func initMonth() {
            daysInMonth = WorkingTime.daysInMonth(last.month, last.year)

            byMonthDay = normalizeByMonthDayRules(last.year, last.month, byData["BYMONTHDAY"] ?? [])

            dateLen = byMonthDay.count

            // For the case of more than one occurrence in one month we have to be sure to start
            // searching after the last found date or at the last BYMONTHDAY, unless we are
            // initializing the iterator because in this case we have to consider the last found
            // date too.
            while dateIdx < byMonthDay.count && byMonthDay[dateIdx] <= lastDay
                && !(isInit && byMonthDay[dateIdx] == lastDay) && dateIdx < dateLen - 1
            {
                dateIdx += 1
            }
        }

        func nextMonth() {
            // since the day is incremented at the start of the loop below, we need to start at 0
            lastDay = 0
            incrementMonth()
            dateIdx = 0
            initMonth()
        }

        initMonth()

        // should come after initMonth
        if isInit {
            lastDay -= 1
        }

        // Use a counter to avoid an infinite loop with malformed rules. Stop checking after 4
        // years so we consider also a leap year.
        var monthsCounter = 48

        while dataIsValid == 0 && monthsCounter != 0 {
            monthsCounter -= 1
            // increment the current date. This is really important otherwise we may fall into the
            // infinite loop trap. The initial date takes care of the case where the current date
            // is the date we are looking for.
            date = lastDay + 1

            if date > daysInMonth {
                nextMonth()
                continue
            }

            // find next date
            let next: Int? = dateIdx < byMonthDay.count ? byMonthDay[dateIdx] : nil
            dateIdx += 1

            // this logic is dependent on the BYMONTHDAYS being in order (which is done by
            // #normalizeByMonthDayRules)
            if let next, next >= date {
                // if the next month day is in the future jump to it.
                lastDay = next
            } else {
                // in this case the 'next' monthday has past we must move to the month.
                nextMonth()
                continue
            }

            // Now we can loop through the day rules to see if one matches the current month date.
            for dayIdx in 0..<dayLen {
                let (pos, dow) = ruleDayOfWeek(byDay[dayIdx])

                last.day = lastDay
                if last.isNthWeekDay(dow, pos) {
                    // when we find the valid one we can mark the conditions as met and break the
                    // loop. (Because we have this condition above it will also break the parent
                    // loop).
                    dataIsValid = 1
                    break
                }
            }

            // It is completely possible that the combination cannot be matched in the current
            // month. When we reach the end of possible combinations in the current month we
            // iterate to the next one. since dateIdx is incremented right after getting "next", we
            // don't need dateLen -1 here.
            if dataIsValid == 0 && dateIdx == dateLen {
                nextMonth()
                continue
            }
        }

        if monthsCounter <= 0 {
            // Checked 4 years without finding a Byday that matches a Bymonthday. Maybe the rule is
            // not correct.
            throw ICalRecurrenceError.invalidRule(
                "Malformed values in BYDAY combined with BYMONTHDAY parts")
        }

        return dataIsValid
    }

    private func nextMonth() throws -> Int {
        var dataValid = 1

        if nextHour() == 0 {
            return dataValid
        }

        if rule.has("BYDAY") && rule.has("BYMONTHDAY") {
            dataValid = try byDayAndMonthDay()
        } else if rule.has("BYDAY") {
            let daysInMonth = WorkingTime.daysInMonth(last.month, last.year)
            var setpos = 0
            var setposTotal = 0

            if rule.has("BYSETPOS") {
                let lastDay = last.day
                var day = 1
                while day <= daysInMonth {
                    last.day = day
                    if isDayInByDay(last) != 0 {
                        setposTotal += 1
                        if day <= lastDay {
                            setpos += 1
                        }
                    }
                    day += 1
                }
                last.day = lastDay
            }

            dataValid = 0
            var day = last.day + 1
            while day <= daysInMonth {
                last.day = day

                if isDayInByDay(last) != 0 {
                    if !rule.has("BYSETPOS") {
                        dataValid = 1
                        break
                    }
                    setpos += 1
                    if checkSetPosition(setpos) || checkSetPosition(setpos - setposTotal - 1) {
                        dataValid = 1
                        break
                    }
                }
                day += 1
            }

            if day > daysInMonth {
                last.day = 1
                incrementMonth()

                if isDayInByDay(last) != 0 {
                    if !rule.has("BYSETPOS") || checkSetPosition(1) {
                        dataValid = 1
                    }
                } else {
                    dataValid = 0
                }
            }
        } else if rule.has("BYMONTHDAY") {
            byIndices["BYMONTHDAY", default: 0] += 1

            if byIndices["BYMONTHDAY", default: 0] >= (byData["BYMONTHDAY"] ?? []).count {
                byIndices["BYMONTHDAY"] = 0
                incrementMonth()
                if byIndices["BYMONTHDAY", default: 0] >= (byData["BYMONTHDAY"] ?? []).count {
                    return 0
                }
            }

            let daysInMonth = WorkingTime.daysInMonth(last.month, last.year)
            var day = (byData["BYMONTHDAY"] ?? [])[byIndices["BYMONTHDAY", default: 0]]

            if day < 0 {
                day = daysInMonth + day + 1
            }

            if day > daysInMonth {
                last.day = 1
                dataValid = isDayInByDay(last)
            } else {
                last.day = day
            }
        } else {
            incrementMonth()
            let daysInMonth = WorkingTime.daysInMonth(last.month, last.year)
            let first = (byData["BYMONTHDAY"] ?? []).first
            if let first, first > daysInMonth {
                dataValid = 0
            } else if let first {
                last.day = first
            }
        }

        return dataValid
    }

    private func nextWeekdayByWeek() -> Int {
        var endOfData = 0

        if nextHour() == 0 {
            return endOfData
        }

        if !rule.has("BYDAY") {
            return 1
        }
        let byDay = self.byDay ?? []

        while true {
            let tt = WorkingTime()
            byIndices["BYDAY", default: 0] += 1

            if byIndices["BYDAY"] == byDay.count {
                byIndices["BYDAY"] = 0
                endOfData = 1
            }

            let codedDay = byDay[byIndices["BYDAY", default: 0]]
            var (_, dow) = ruleDayOfWeek(codedDay)

            dow -= rule.weekStart

            if dow < 0 {
                dow += 7
            }

            tt.year = last.year
            tt.month = last.month
            tt.day = last.day

            let startOfWeek = tt.startDoyWeek(rule.weekStart)

            if dow + startOfWeek < 1 {
                // The selected date is in the previous year
                if endOfData == 0 {
                    continue
                }
            }

            let next = WorkingTime.fromDayOfYear(startOfWeek + dow, last.year)

            last.year = next.year
            last.month = next.month
            last.day = next.day

            return endOfData
        }
    }

    private func nextYear() throws -> Int {
        if nextHour() == 0 {
            return 0
        }

        daysIndex += 1
        if days.isEmpty || daysIndex == days.count {
            daysIndex = 0
            incrementYear(rule.interval)
            if rule.has("BYMONTHDAY") {
                byData["BYMONTHDAY"] = normalizeByMonthDayRules(
                    last.year, last.month, rule.numbers("BYMONTHDAY") ?? [])
            }
            try expandYearDays(last.year)
            if days.isEmpty {
                return 0
            }
        }

        return nextByYearDay()
    }

    private func nextByYearDay() -> Int {
        var doy = days[daysIndex]
        var year = last.year

        if abs(doy) == 366 && !WorkingTime.isLeapYear(last.year) {
            return 0
        }

        if doy < 1 {
            // Time.fromDayOfYear(doy, year) indexes relative to the start of the given year. That
            // is different from the semantics of BYYEARDAY where negative indexes are an offset
            // from the end of the given year.
            doy += 1
            year += 1
        }
        let next = WorkingTime.fromDayOfYear(doy, year)
        last.day = next.day
        last.month = next.month

        return 1
    }

    /// The position and weekday of a BYDAY value, found the way ical.js's unanchored pattern
    /// `/([+-]?[0-9])?(MO|TU|WE|TH|FR|SA|SU)/` finds them: only the digit next to the weekday
    /// counts, so `12MO` reads as the 2nd Monday and `-12MO` as the 2nd, not the 12th from last.
    private func ruleDayOfWeek(_ dow: String, _ aWeekStart: Int = 0) -> (pos: Int, dow: Int) {
        let chars = Array(dow.unicodeScalars)
        func dayName(at index: Int) -> String? {
            guard index + 2 <= chars.count else { return nil }
            let name = String(String.UnicodeScalarView(chars[index..<index + 2]))
            return ICalRecurrenceRule.dayNumbers[name] != nil ? name : nil
        }
        func isDigit(_ index: Int) -> Bool {
            index < chars.count && chars[index].value >= 48 && chars[index].value <= 57
        }
        for start in chars.indices {
            // With a sign and a digit, then with a digit alone, then with neither.
            if chars[start] == "+" || chars[start] == "-", isDigit(start + 1),
                let name = dayName(at: start + 2)
            {
                let digit = Int(chars[start + 1].value) - 48
                let pos = chars[start] == "-" ? -digit : digit
                return (pos, ICalRecurrenceRule.icalDayToNumericDay(name, aWeekStart))
            }
            if isDigit(start), let name = dayName(at: start + 1) {
                return (
                    Int(chars[start].value) - 48, ICalRecurrenceRule.icalDayToNumericDay(name, aWeekStart)
                )
            }
            if let name = dayName(at: start) {
                return (0, ICalRecurrenceRule.icalDayToNumericDay(name, aWeekStart))
            }
        }
        return (0, 0)
    }

    private func value(of unit: Unit) -> Int {
        switch unit {
        case .second: last.second
        case .minute: last.minute
        case .hour: last.hour
        case .monthday: last.day
        }
    }

    private func setValue(_ value: Int, of unit: Unit) {
        switch unit {
        case .second: last.second = value
        case .minute: last.minute = value
        case .hour: last.hour = value
        case .monthday: last.day = value
        }
    }

    private func increment(_ unit: Unit, _ inc: Int) {
        switch unit {
        case .second: incrementSecond(inc)
        case .minute: incrementMinute(inc)
        case .hour: incrementHour(inc)
        case .monthday: incrementMonthday(inc)
        }
    }

    private func nextGeneric(
        _ aRuleType: String, _ aInterval: ICalRecurrenceRule.Frequency, _ aDateAttr: Unit,
        _ aFollowingAttr: Unit, previous aPreviousIncr: (() -> Int)?
    ) -> Int {
        let hasByRule = byData[aRuleType] != nil
        let thisFreq = rule.frequency == aInterval
        var endOfData = 0

        if let aPreviousIncr, aPreviousIncr() == 0 {
            return endOfData
        }

        if let dta = byData[aRuleType] {
            byIndices[aRuleType, default: 0] += 1

            if byIndices[aRuleType] == dta.count {
                byIndices[aRuleType] = 0
                endOfData = 1
            }
            setValue(dta[byIndices[aRuleType, default: 0]], of: aDateAttr)
        } else if thisFreq {
            increment(aDateAttr, rule.interval)
        }

        if hasByRule && endOfData != 0 && thisFreq {
            increment(aFollowingAttr, 1)
        }

        return endOfData
    }

    private func incrementMonthday(_ inc: Int) {
        var i = 0
        while i < inc {
            let daysInMonth = WorkingTime.daysInMonth(last.month, last.year)
            last.day += 1

            if last.day > daysInMonth {
                last.day -= daysInMonth
                incrementMonth()
            }
            i += 1
        }
    }

    private func incrementMonth() {
        last.day = 1
        if rule.has("BYMONTH"), let months = byData["BYMONTH"] {
            byIndices["BYMONTH", default: 0] += 1

            if byIndices["BYMONTH"] == months.count {
                byIndices["BYMONTH"] = 0
                incrementYear(1)
            }

            last.month = months[byIndices["BYMONTH", default: 0]]
        } else {
            if rule.frequency == .monthly {
                last.month += rule.interval
            } else {
                last.month += 1
            }

            last.month -= 1
            let years = last.month / 12
            last.month %= 12
            last.month += 1

            if years != 0 {
                incrementYear(years)
            }
        }

        if rule.has("BYMONTHDAY") {
            byData["BYMONTHDAY"] = normalizeByMonthDayRules(
                last.year, last.month, rule.numbers("BYMONTHDAY") ?? [])
        }
    }

    private func incrementYear(_ inc: Int) {
        // Don't jump into the next month if this.last is Feb 29.
        last.day = 1
        last.year += inc
    }

    private func incrementGeneric(_ inc: Int, _ aDateAttr: Unit, _ aFactor: Int, _ aNextIncrement: Unit) {
        setValue(value(of: aDateAttr) + inc, of: aDateAttr)
        let nextunit = value(of: aDateAttr) / aFactor
        setValue(value(of: aDateAttr) % aFactor, of: aDateAttr)
        if nextunit != 0 {
            increment(aNextIncrement, nextunit)
        }
    }

    /// Works out the days of one year a YEARLY rule falls on, as day-of-year numbers.
    private func expandYearDays(_ aYear: Int) throws {
        let t = WorkingTime()
        days = []

        // We need our own copy with a few keys set
        var parts: Set<String> = []
        for part in ["BYDAY", "BYWEEKNO", "BYMONTHDAY", "BYMONTH", "BYYEARDAY"] where rule.has(part) {
            parts.insert(part)
        }
        let byMonth = byData["BYMONTH"] ?? []
        let byMonthDay = byData["BYMONTHDAY"] ?? []
        let byWeekNo = byData["BYWEEKNO"] ?? []
        let byYearDay = byData["BYYEARDAY"] ?? []

        if parts.contains("BYMONTH") && parts.contains("BYWEEKNO") {
            var valid = 1
            var validWeeks: Set<Int> = []
            t.year = aYear
            t.isDate = true

            // ical.js reuses the outer loop's counter for the inner loop, so the outer loop ends
            // as soon as a week number reaches the count of months. Kept as it is.
            var monthIdx = 0
            while monthIdx < byMonth.count {
                let month = byMonth[monthIdx]
                t.month = month
                t.day = 1
                let firstWeek = try t.weekNumber(rule.weekStart)
                t.day = WorkingTime.daysInMonth(month, aYear)
                let lastWeek = try t.weekNumber(rule.weekStart)
                monthIdx = firstWeek
                while monthIdx < lastWeek {
                    validWeeks.insert(monthIdx)
                    monthIdx += 1
                }
                monthIdx += 1
            }

            var weekIdx = 0
            while weekIdx < byWeekNo.count && valid != 0 {
                let weekno = byWeekNo[weekIdx]
                if weekno < 52 {
                    // ical.js looks the week up by its position in the list, not by its number.
                    valid &= validWeeks.contains(weekIdx) ? 1 : 0
                } else {
                    valid = 0
                }
                weekIdx += 1
            }

            if valid != 0 {
                parts.remove("BYMONTH")
            } else {
                parts.remove("BYWEEKNO")
            }
        }

        let partCount = parts.count

        if partCount == 0 {
            let t1 = dtstart.clone()
            t1.year = last.year
            days.append(t1.dayOfYear())
        } else if partCount == 1 && parts.contains("BYMONTH") {
            for month in byMonth {
                let t2 = dtstart.clone()
                t2.year = aYear
                t2.month = month
                t2.isDate = true
                days.append(t2.dayOfYear())
            }
        } else if partCount == 1 && parts.contains("BYMONTHDAY") {
            for var monthday in byMonthDay {
                let t3 = dtstart.clone()
                if monthday < 0 {
                    let daysInMonth = WorkingTime.daysInMonth(t3.month, aYear)
                    monthday = monthday + daysInMonth + 1
                }
                t3.day = monthday
                t3.year = aYear
                t3.isDate = true
                days.append(t3.dayOfYear())
            }
        } else if partCount == 2 && parts.contains("BYMONTHDAY") && parts.contains("BYMONTH") {
            for month in byMonth {
                let daysInMonth = WorkingTime.daysInMonth(month, aYear)
                for var monthday in byMonthDay {
                    if monthday < 0 {
                        monthday = monthday + daysInMonth + 1
                    }
                    t.day = monthday
                    t.month = month
                    t.year = aYear
                    t.isDate = true

                    days.append(t.dayOfYear())
                }
            }
        } else if partCount == 1 && parts.contains("BYWEEKNO") {
            // TODO unimplemented in libical
        } else if partCount == 2 && parts.contains("BYWEEKNO") && parts.contains("BYMONTHDAY") {
            // TODO unimplemented in libical
        } else if partCount == 1 && parts.contains("BYDAY") {
            days += expandByDay(aYear)
        } else if partCount == 2 && parts.contains("BYDAY") && parts.contains("BYMONTH") {
            for month in byMonth {
                let daysInMonth = WorkingTime.daysInMonth(month, aYear)

                t.year = aYear
                t.month = month
                t.day = 1
                t.isDate = true

                let firstDow = t.dayOfWeek()
                let doyOffset = t.dayOfYear() - 1

                t.day = daysInMonth
                let lastDow = t.dayOfWeek()

                if rule.has("BYSETPOS") {
                    var byMonthDays: [Int] = []
                    var day = 1
                    while day <= daysInMonth {
                        t.day = day
                        if isDayInByDay(t) != 0 {
                            byMonthDays.append(day)
                        }
                        day += 1
                    }

                    for spIndex in byMonthDays.indices {
                        if checkSetPosition(spIndex + 1) || checkSetPosition(spIndex - byMonthDays.count) {
                            days.append(doyOffset + byMonthDays[spIndex])
                        }
                    }
                } else {
                    for codedDay in byDay ?? [] {
                        let (pos, dow) = ruleDayOfWeek(codedDay)

                        let firstMatchingDay = ((dow + 7 - firstDow) % 7) + 1
                        let lastMatchingDay = daysInMonth - ((lastDow + 7 - dow) % 7)

                        if pos == 0 {
                            var day = firstMatchingDay
                            while day <= daysInMonth {
                                days.append(doyOffset + day)
                                day += 7
                            }
                        } else if pos > 0 {
                            let monthDay = firstMatchingDay + (pos - 1) * 7

                            if monthDay <= daysInMonth {
                                days.append(doyOffset + monthDay)
                            }
                        } else {
                            let monthDay = lastMatchingDay + (pos + 1) * 7

                            if monthDay > 0 {
                                days.append(doyOffset + monthDay)
                            }
                        }
                    }
                }
            }
            // Return dates in order of occurrence (1,2,3,...) instead of by groups of weekdays
            // (1,8,15,...,2,9,16,...).
            days = stableSorted(days) { $0 - $1 }
        } else if partCount == 2 && parts.contains("BYDAY") && parts.contains("BYMONTHDAY") {
            let expandedDays = expandByDay(aYear)

            for day in expandedDays {
                let tt = WorkingTime.fromDayOfYear(day, aYear)
                if byMonthDay.contains(tt.day) {
                    days.append(day)
                }
            }
        } else if partCount == 3 && parts.contains("BYDAY") && parts.contains("BYMONTHDAY")
            && parts.contains("BYMONTH")
        {
            let expandedDays = expandByDay(aYear)

            for day in expandedDays {
                let tt = WorkingTime.fromDayOfYear(day, aYear)

                if byMonth.contains(tt.month) && byMonthDay.contains(tt.day) {
                    days.append(day)
                }
            }
        } else if partCount == 2 && parts.contains("BYDAY") && parts.contains("BYWEEKNO") {
            let expandedDays = expandByDay(aYear)

            for day in expandedDays {
                let tt = WorkingTime.fromDayOfYear(day, aYear)
                let weekno = try tt.weekNumber(rule.weekStart)

                // ical.js tests `indexOf(weekno)` for truth, which is false only for the first
                // listed week and true for every week that is not listed at all.
                if byWeekNo.firstIndex(of: weekno) != 0 {
                    days.append(day)
                }
            }
        } else if partCount == 3 && parts.contains("BYDAY") && parts.contains("BYWEEKNO")
            && parts.contains("BYMONTHDAY")
        {
            // TODO unimplemted in libical
        } else if partCount == 1 && parts.contains("BYYEARDAY") {
            days += byYearDay
        } else if partCount == 2 && parts.contains("BYYEARDAY") && parts.contains("BYDAY") {
            let daysInYear = WorkingTime.isLeapYear(aYear) ? 366 : 365
            let expandedDays = Set(expandByDay(aYear))

            for var doy in byYearDay {
                if doy < 0 {
                    doy += daysInYear + 1
                }

                if expandedDays.contains(doy) {
                    days.append(doy)
                }
            }
        } else {
            days = []
        }

        let daysInYear = WorkingTime.isLeapYear(aYear) ? 366 : 365
        days = stableSorted(days) { a, b in
            let x = a < 0 ? a + daysInYear + 1 : a
            let y = b < 0 ? b + daysInYear + 1 : b
            return x - y
        }
    }

    private func expandByDay(_ aYear: Int) -> [Int] {
        var daysList: [Int] = []
        let tmp = last.clone()

        tmp.year = aYear
        tmp.month = 1
        tmp.day = 1
        tmp.isDate = true

        let startDow = tmp.dayOfWeek()

        tmp.month = 12
        tmp.day = 31
        tmp.isDate = true

        let endDow = tmp.dayOfWeek()
        let endYearDay = tmp.dayOfYear()

        for day in byDay ?? [] {
            var (pos, dow) = ruleDayOfWeek(day)

            if pos == 0 {
                let tmpStartDoy = ((dow + 7 - startDow) % 7) + 1

                var doy = tmpStartDoy
                while doy <= endYearDay {
                    daysList.append(doy)
                    doy += 7
                }
            } else if pos > 0 {
                let first: Int
                if dow >= startDow {
                    first = dow - startDow + 1
                } else {
                    first = dow - startDow + 8
                }

                daysList.append(first + (pos - 1) * 7)
            } else {
                let lastDay: Int
                pos = -pos

                if dow <= endDow {
                    lastDay = endYearDay - endDow + dow
                } else {
                    lastDay = endYearDay - endDow + dow - 7
                }

                daysList.append(lastDay - (pos - 1) * 7)
            }
        }
        return daysList
    }

    private func isDayInByDay(_ tt: WorkingTime) -> Int {
        if let byDay {
            for day in byDay {
                let (pos, dow) = ruleDayOfWeek(day)
                let thisDow = tt.dayOfWeek()

                if (pos == 0 && dow == thisDow) || tt.nthWeekDay(dow, pos) == tt.day {
                    return 1
                }
            }
        }

        return 0
    }

    /// Whether BYSETPOS lists this position.
    private func checkSetPosition(_ aPos: Int) -> Bool {
        if rule.has("BYSETPOS") {
            return (byData["BYSETPOS"] ?? []).contains(aPos)
        }
        return false
    }

    private func sortByDayRules() {
        guard var aRules = byDay else { return }
        for i in aRules.indices {
            for j in 0..<i {
                let one = ruleDayOfWeek(aRules[j], rule.weekStart).dow
                let two = ruleDayOfWeek(aRules[i], rule.weekStart).dow

                if one > two {
                    aRules.swapAt(i, j)
                }
            }
        }
        byDay = aRules
    }

    private func isContracting(_ aRuleType: String) -> Bool {
        guard let freq = rule.frequency, let index = RecurIterator.indexMap[aRuleType],
            let row = RecurIterator.expandMap[freq], index < row.count
        else { return false }
        return row[index] == Expand.contract
    }

    private func checkContractRestriction(_ aRuleType: String, _ v: Int) -> Bool {
        if let ruleType = byData[aRuleType], isContracting(aRuleType) {
            return ruleType.contains(v)
        }
        // Not a contracting byrule or has no data, test passes
        return true
    }

    private func checkContractRestrictionByDay(_ v: String) -> Bool {
        if let byDay, isContracting("BYDAY") {
            // Compared as text, so a positioned value such as 1MO never matches.
            return byDay.contains(v)
        }
        return true
    }

    private func checkContractingRules() throws -> Bool {
        // Counted even when the date fits: ical.js also passes over the ones before the series
        // starts.
        stepsSinceLast += 1
        stepsTotal += 1
        if stepsSinceLast > RecurIterator.maxStepsPerOccurrence || stepsTotal > RecurIterator.maxSteps {
            throw RuleExhaustedError()
        }
        return try matchesContractingRules()
    }

    private func matchesContractingRules() throws -> Bool {
        let dow = last.dayOfWeek()
        let weekNo = try last.weekNumber(rule.weekStart)
        let doy = last.dayOfYear()

        return checkContractRestriction("BYSECOND", last.second)
            && checkContractRestriction("BYMINUTE", last.minute)
            && checkContractRestriction("BYHOUR", last.hour)
            && checkContractRestrictionByDay(ICalRecurrenceRule.numericDayToIcalDay(dow))
            && checkContractRestriction("BYWEEKNO", weekNo)
            && checkContractRestriction("BYMONTHDAY", last.day)
            && checkContractRestriction("BYMONTH", last.month)
            && checkContractRestriction("BYYEARDAY", doy)
    }

    private func setupDefaults(_ aRuleType: String, _ req: ICalRecurrenceRule.Frequency, _ deftime: Int)
        -> Int
    {
        if !isContracting(aRuleType) {
            if byData[aRuleType] == nil {
                byData[aRuleType] = [deftime]
            }
            if rule.frequency != req {
                return byData[aRuleType]?.first ?? deftime
            }
        }
        return deftime
    }
}
