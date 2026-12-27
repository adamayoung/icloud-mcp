/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// The public face of the iterator ported from ical.js 2.2.1, lib/ical/recur_iterator.js.

/// Steps through the occurrences of one RRULE from an event's start, as ical.js does.
///
/// Not `Sendable`: use one iterator from one task.
public final class ICalRecurrenceIterator: IteratorProtocol {
    private let iterator: RecurIterator
    private var failure: (any Error)?

    /// - Throws: When ical.js refuses the rule outright, e.g. BYYEARDAY in a MONTHLY rule. A rule
    ///   that can simply never occur gives an iterator with no occurrences instead.
    public init(rule: ICalRecurrenceRule, start: ICalTime) throws {
        iterator = try RecurIterator(rule: rule, dtstart: WorkingTime(start))
    }

    /// True once the rule has ended.
    public var isComplete: Bool { iterator.completed }

    /// The next occurrence, or `nil` when the rule has ended.
    ///
    /// - Throws: Where ical.js throws while stepping, and also when no occurrence turns up within
    ///   50,000 candidates, where ical.js would loop forever.
    public func nextOccurrence() throws -> ICalTime? {
        try iterator.next()?.snapshot
    }

    /// `IteratorProtocol`: ends the sequence at an error. Use `nextOccurrence()` to see it.
    public func next() -> ICalTime? {
        do {
            return try nextOccurrence()
        } catch {
            failure = error
            return nil
        }
    }

    /// The error that ended `next()`, if one did.
    public var error: (any Error)? { failure }
}
