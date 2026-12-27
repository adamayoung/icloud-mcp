# Recurrence: where the Swift engine copies ical.js

`ICalRecurrence` is a line-for-line port of the recurrence code in ical.js 2.2.1 (`time.js`,
`duration.js`, `recur.js`, `recur_iterator.js`, `recur_expansion.js`, `period.js`, `timezone.js` and
the occurrence parts of `event.js`). It gives the answers ical.js gives, including the ones that are
wrong by RFC 5545, so that the two servers can be compared until cutover. This file lists those
answers. Each is worth deciding on after cutover; none should be fixed before, because the
comparison would then report it as a difference.

## How it is checked

- `npm run parity -- --candidate "<bin>/recur-parity" --op recur.rule --op recur.series` runs
  generated rules and whole events through both engines (`docs/parity.md` at the repository root).
  On 2026-12-27: seed 1, 5,000 generated cases and the stored ones per operation, 5,338 of 5,338
  rules and 5,150 of 5,150 series the same; seeds 2 and 3 with 20,000 generated cases, 20,338 of
  20,338 rules (both seeds) and 20,150 of 20,150 series (seed 2; the seed 3 series run was cut
  short) the same.
- `swift test` runs the stored cases in `test/fixtures/parity/recur.*.jsonl` through the same code
  (`RecurParityTests`), and `ICalRecurrenceTests` holds one case for most rows below.
- The series comparison reads events with a small stand-in parser (`RecurParity/MiniCalendar.swift`).
  The calendar module reads them with `ContentLineKit` and has to run the series comparison again.

## Rules

| Rule                                                                        | What ical.js does                                                                                                                  | RFC 5545                                          |
| --------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------- |
| `FREQ=YEARLY;BYWEEKNO=n`                                                    | No occurrences at all, not even the start                                                                                          | Every day of that week (with the start's weekday) |
| `FREQ=YEARLY;BYWEEKNO=a,b;BYDAY=MO`                                         | Every Monday of the year except in the first listed week                                                                           | Mondays of the listed weeks                       |
| `BYSETPOS`                                                                  | Used only for `MONTHLY` with `BYDAY` and `YEARLY` with `BYDAY` and `BYMONTH`; ignored elsewhere (`WEEKLY`, `DAILY`, `HOURLY`, ...) | Applies to every frequency                        |
| `BYDAY=12MO`, `BYDAY=-12MO`                                                 | Read by the last digit, as positive: the 2nd Monday                                                                                | 12th Monday, 12th from the end                    |
| `FREQ=DAILY` or faster with `BYDAY=2MO`                                     | Never matches: only the start comes back                                                                                           | Not allowed with these frequencies                |
| `FREQ=MONTHLY;BYDAY=6MO` and other impossible positions                     | Error                                                                                                                              | No occurrences                                    |
| `FREQ=MONTHLY;BYYEARDAY`, `BYYEARDAY` with `BYMONTH`, some other part mixes | Error                                                                                                                              | Allowed (the parts limit each other)              |
| `FREQ=YEARLY` on 29 February                                                | 1 March in other years                                                                                                             | Skipped in other years                            |
| `COUNT=0`                                                                   | No limit                                                                                                                           | Not allowed                                       |
| Negative `COUNT`                                                            | No occurrences at all                                                                                                              | Not allowed                                       |
| `INTERVAL` below 1                                                          | Read as 1                                                                                                                          | Not allowed                                       |
| Numbers such as `BYHOUR=3x`                                                 | Read as 3 (`parseInt`); `1e3` is refused                                                                                           | Not allowed                                       |
| Repeated values (`BYDAY=MO,MO`)                                             | Dropped                                                                                                                            | Allowed, no meaning                               |
| `UNTIL` without a zone, start with a zone                                   | `UNTIL` is compared as if it were UTC                                                                                              | Must be UTC or match the start                    |
| Start that doesn't fit the rule                                             | Returned first all the same                                                                                                        | Start should fit the rule                         |
| Start with fields out of range (`20261340T250000`)                          | Steps from the fields as written                                                                                                   | Not a valid date                                  |
| Week numbers of a time in a zone                                            | Worked out from the instant with the zone's offset, not from the local date alone                                                  | Local date decides                                |
| Years up to 1752                                                            | Julian leap years                                                                                                                  | Proleptic Gregorian                               |
| Years 0 to 99                                                               | Read as 1900 to 1999 when turned into an instant                                                                                   | Not used                                          |

## Whole events

| Case                                                  | What ical.js does                                                                                                                       | RFC 5545                          |
| ----------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------- |
| `RDATE` equal to an occurrence of the rule            | Listed twice                                                                                                                            | Listed once                       |
| `RDATE` and no `RRULE`                                | The start is left out when it is not itself an `RDATE`                                                                                  | Start is the first occurrence     |
| `RDATE` with a `PERIOD` value                         | Error when the list reaches it (`ICalRecurrenceError.periodOccurrence`)                                                                 | An occurrence with its own length |
| `EXDATE` earlier than the dates before it in the list | Can be missed: exclusions are read in order                                                                                             | Order has no meaning              |
| More than 500 excluded occurrences in a row           | Error                                                                                                                                   | No limit                          |
| More than one `RRULE`                                 | Occurrences can be doubled or dropped                                                                                                   | Union of the rules (deprecated)   |
| No `DTSTART`                                          | The engine lists from year 0. The TypeScript server refuses such a series before it gets here, and the calendar module must do the same | Not valid                         |
| Override with `RANGE=THISANDFUTURE`                   | Later occurrences move by the override's shift and take its length                                                                      | As ical.js                        |
| `TZOFFSETFROM`/`TZOFFSETTO` with seconds              | Seconds dropped                                                                                                                         | Seconds kept                      |
| `TZID` with no matching `VTIMEZONE`                   | Floating time (the server then handles named zones itself)                                                                              | Up to the reader                  |

## Limits that are ours, not ical.js's

- A rule that can never happen (`FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30`) makes ical.js loop forever.
  Both servers stop a rule after 50,000 dates tried for one occurrence or 250,000 for the series,
  and the series then ends with what it has (`RecurIterator.maxStepsPerOccurrence`, `maxSteps`;
  `src/tools/calendar/recurrenceLimit.ts`). The two limits have to change together.
- A `VTIMEZONE` rule is expanded to at most 200,000 changes (`ICalTimeZone`), after which using the
  zone throws `ICalRecurrenceError.timeZoneTooLarge`.
