import { describe, expect, it } from 'vitest';
import {
  newEventIcs,
  updatedEventIcs,
  withoutOccurrence,
  type EventFields,
} from '../../src/tools/calendar/edit.js';
import { expandEvents, findEvent } from '../../src/tools/calendar/events.js';
import { vtimezoneLines } from '../../src/tools/calendar/vtimezone.js';

const source = { id: 'home/x.ics', calendarId: 'home', calendarName: 'Home' };
const now = new Date('2026-12-03T12:00:00Z');
const LONDON = 'TZID=Europe/London';

const ics = (...lines: string[]) =>
  [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    ...vtimezoneLines('Europe/London', 2026, 2036),
    ...vtimezoneLines('America/New_York', 2026, 2036),
    ...lines,
    'END:VCALENDAR',
  ].join('\r\n');

const event = (...lines: string[]) => [
  'BEGIN:VEVENT',
  'UID:series-1',
  'DTSTAMP:20261101T000000Z',
  ...lines,
  'END:VEVENT',
];

/** A London series, 09:00 to 09:30 from Monday 7 December 2026. */
const series = (...lines: string[]) =>
  event(`DTSTART;${LONDON}:20261207T090000`, `DTEND;${LONDON}:20261207T093000`, ...lines);

/** Starts of every occurrence from December 2026 to the end of 2027. */
const occurrences = (text: string) =>
  expandEvents(text, source, Date.UTC(2026, 11, 1), Date.UTC(2028, 0, 1), {
    rangeTimeZone: 'UTC',
  }).map((e) => e.event);
const starts = (text: string) =>
  occurrences(text)
    .map((e) => e.start.slice(0, 16))
    .sort();
const minutes = (e: { start: string; end: string }) =>
  (Date.parse(e.end) - Date.parse(e.start)) / 60_000;

function update(text: string, fields: EventFields, recurrenceId?: string) {
  const current = findEvent(text, source, recurrenceId, { rangeTimeZone: 'UTC' });
  if (!current) throw new Error('no such event');
  return updatedEventIcs(text, fields, {
    recurrenceId,
    floatingZone: 'UTC',
    defaultZone: 'Europe/London',
    current,
    now,
  });
}

describe('moving a series to other days', () => {
  it('moves a weekly rule’s day, so a cancelled date stays cancelled', () => {
    const before = ics(
      ...series('RRULE:FREQ=WEEKLY;BYDAY=MO;COUNT=4', `EXDATE;${LONDON}:20261214T090000`),
    );
    const after = update(before, { start: '2026-12-08T09:00' }).ics;
    expect(after).toContain('BYDAY=TU');
    expect(starts(after)).toEqual(['2026-12-08T09:00', '2026-12-22T09:00', '2026-12-29T09:00']);
  });

  it('turns every day of the rule, keeping which days share a week', () => {
    const before = ics(...series('RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR;COUNT=4'));
    expect(starts(before)).toEqual([
      '2026-12-07T09:00',
      '2026-12-11T09:00',
      '2026-12-21T09:00',
      '2026-12-25T09:00',
    ]);
    // Three days later: Thursday and the Monday after it.
    expect(starts(update(before, { start: '2026-12-10T09:00' }).ics)).toEqual([
      '2026-12-10T09:00',
      '2026-12-14T09:00',
      '2026-12-24T09:00',
      '2026-12-28T09:00',
    ]);
  });

  it('asks for the rule when the new day is already one of its days', () => {
    const before = ics(
      ...series('RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=6', `EXDATE;${LONDON}:20261216T090000`),
    );
    expect(() => update(before, { start: '2026-12-09T10:00' })).toThrow(/Pass recurrenceRule too/);
    // Given the same days, only the time moves, and the cancelled Wednesday stays cancelled.
    const after = update(before, {
      start: '2026-12-09T10:00',
      recurrenceRule: 'FREQ=WEEKLY;BYDAY=MO,WE;COUNT=4',
    }).ics;
    expect(starts(after)).toEqual(['2026-12-09T10:00', '2026-12-14T10:00', '2026-12-21T10:00']);
  });

  it('moves the day of a monthly or yearly rule', () => {
    const monthly = ics(
      ...series('RRULE:FREQ=MONTHLY;BYMONTHDAY=7;COUNT=3', `EXDATE;${LONDON}:20270107T090000`),
    );
    expect(starts(update(monthly, { start: '2026-12-09T09:00' }).ics)).toEqual([
      '2026-12-09T09:00',
      '2027-02-09T09:00',
    ]);
    const yearly = ics(...series('RRULE:FREQ=YEARLY;BYMONTH=12;BYMONTHDAY=7;COUNT=2'));
    expect(update(yearly, { start: '2027-01-02T09:00' }).ics).toMatch(
      /RRULE:.*BYMONTH=1(;|\r).*BYMONTHDAY=2|RRULE:.*BYMONTHDAY=2;.*BYMONTH=1\r/,
    );
  });

  it('refuses moves it can’t follow rather than guessing', () => {
    const firstMonday = ics(...series('RRULE:FREQ=MONTHLY;BYDAY=1MO;COUNT=3'));
    expect(() => update(firstMonday, { start: '2026-12-08T09:00' })).toThrow(/recurrenceRule/);
    // The time alone can still change.
    expect(starts(update(firstMonday, { start: '2026-12-07T10:00' }).ics)).toHaveLength(3);
    const cancelled = ics(
      ...series('RRULE:FREQ=MONTHLY;COUNT=3', `EXDATE;${LONDON}:20270107T090000`),
    );
    expect(() => update(cancelled, { start: '2027-01-31T09:00' })).toThrow(/can’t be matched/);
  });

  it('moves extra dates of a series without other exceptions', () => {
    const before = ics(
      ...series('RRULE:FREQ=WEEKLY;COUNT=2', `RDATE;${LONDON}:20261216T090000,20261218T090000`),
    );
    expect(starts(update(before, { start: '2026-12-07T11:00' }).ics)).toEqual([
      '2026-12-07T11:00',
      '2026-12-14T11:00',
      '2026-12-16T11:00',
      '2026-12-18T11:00',
    ]);
  });

  it('drops every exception when the series stops repeating', () => {
    const before = ics(
      ...series('RRULE:FREQ=WEEKLY;COUNT=3', `EXDATE;${LONDON}:20261214T090000`),
      ...event(
        `RECURRENCE-ID;${LONDON}:20261221T090000`,
        `DTSTART;${LONDON}:20261221T150000`,
        `DTEND;${LONDON}:20261221T153000`,
      ),
    );
    const { ics: after, keptOccurrences } = update(before, {
      start: '2026-12-07T10:00',
      recurrenceRule: null,
    });
    expect(starts(after)).toEqual(['2026-12-07T10:00']);
    expect(keptOccurrences).toEqual([]);
  });
});

describe('UNTIL', () => {
  const daily = (until: string) => ics(...series(`RRULE:FREQ=DAILY;UNTIL=${until}`));

  it.each([
    ['at the last start', '20261210T090000Z', '2026-12-07T10:00', 'UNTIL=20261210T100000Z'],
    ['at the end of the day', '20261210T235959Z', '2026-12-07T10:00', 'UNTIL=20261210T235959Z'],
    ['when moving earlier', '20261210T090000Z', '2026-12-07T08:00', 'UNTIL=20261210T090000Z'],
    ['when moving to another day', '20261210T090000Z', '2026-12-09T09:00', '20261212T090000Z'],
    // Midnight on the 11th: the 11th had no occurrence at 09:00, nor should it at 00:00.
    ['before that day’s start', '20261211T000000Z', '2026-12-07T00:00', 'UNTIL=20261210T235959Z'],
  ])('keeps all four occurrences %s', (_name, until, start, expected) => {
    expect(starts(daily(until))).toHaveLength(4);
    const after = update(daily(until), { start }).ics;
    expect(after).toContain(expected);
    expect(starts(after)).toHaveLength(4);
  });

  it('follows a series into another zone', () => {
    const after = update(daily('20261210T090000Z'), {
      start: '2026-12-07T20:00',
      timeZone: 'America/New_York',
    }).ics;
    expect(starts(after)).toEqual([
      '2026-12-07T20:00',
      '2026-12-08T20:00',
      '2026-12-09T20:00',
      '2026-12-10T20:00',
    ]);
  });

  it('keeps the last day of a new timed series given a date', () => {
    const create = (fields: Partial<EventFields>) =>
      newEventIcs(
        { title: 'Course', start: '2026-12-07T09:00', ...fields },
        { uid: 'NEW', now, defaultZone: 'America/New_York' },
      );
    const timed = create({ recurrenceRule: 'FREQ=DAILY;UNTIL=20261210' });
    expect(timed).toContain('UNTIL=20261211T045959Z');
    expect(starts(timed)).toHaveLength(4);
    const allDay = create({
      start: '2026-12-07',
      recurrenceRule: 'FREQ=DAILY;UNTIL=20261211T045959Z',
    });
    expect(allDay).toMatch(/UNTIL=20261210\r\n/);
  });
});

describe('changed occurrences', () => {
  const override = (slot: string, start: string, end: string, title: string) =>
    event(
      `RECURRENCE-ID${slot}`,
      `DTSTART;${LONDON}:${start}`,
      `DTEND;${LONDON}:${end}`,
      `SUMMARY:${title}`,
    );
  const edited = ics(
    ...series('RRULE:FREQ=WEEKLY;COUNT=4', 'SUMMARY:Standup'),
    ...override(`;${LONDON}:20261214T090000`, '20261214T090000', '20261214T093000', 'Demo'),
    ...override(`;${LONDON}:20261221T090000`, '20261221T140000', '20261221T150000', 'Long'),
  );

  it('get the series’ new length unless they had their own', () => {
    const { ics: after, keptOccurrences } = update(edited, { end: '2026-12-07T09:45' });
    const lengths = Object.fromEntries(occurrences(after).map((e) => [e.title, minutes(e)]));
    expect(lengths).toEqual({ Standup: 45, Demo: 45, Long: 60 });
    expect(keptOccurrences).toEqual([{ recurrenceId: '2026-12-21T09:00:00Z', keeps: ['length'] }]);
  });

  it('are reported once with everything they keep', () => {
    const { ics: after, keptOccurrences } = update(edited, {
      start: '2026-12-07T10:00',
      end: '2026-12-07T10:45',
      title: 'Sync',
    });
    expect(starts(after)).toEqual([
      '2026-12-07T10:00',
      '2026-12-14T10:00',
      '2026-12-21T14:00',
      '2026-12-28T10:00',
    ]);
    expect(keptOccurrences).toEqual([
      { recurrenceId: '2026-12-14T10:00:00Z', keeps: ['title'] },
      { recurrenceId: '2026-12-21T10:00:00Z', keeps: ['start', 'length', 'title'] },
    ]);
  });

  it('move with the series when their slot is stored in UTC', () => {
    const before = ics(
      ...series('RRULE:FREQ=WEEKLY;COUNT=2', 'SUMMARY:Standup'),
      ...override(':20261214T090000Z', '20261214T090000', '20261214T093000', 'Demo'),
    );
    const after = update(before, { start: '2026-12-07T10:00' }).ics;
    expect(after).toContain(`RECURRENCE-ID;${LONDON}:20261214T100000\r\n`);
    expect(starts(after)).toEqual(['2026-12-07T10:00', '2026-12-14T10:00']);
  });

  it('are deleted with an EXDATE in the series’ zone, even when stored in UTC', () => {
    const before = ics(
      ...event(
        'DTSTART;TZID=America/New_York:20261207T090000',
        'DTEND;TZID=America/New_York:20261207T100000',
        'RRULE:FREQ=WEEKLY;COUNT=3',
      ),
      ...override(':20261214T140000Z', '20261214T160000', '20261214T170000', 'Moved'),
    );
    const after = withoutOccurrence(before, '2026-12-14T14:00:00Z', 'UTC', now) ?? '';
    expect(after).toContain('EXDATE;TZID=America/New_York:20261214T090000\r\n');
    expect(starts(after)).toEqual(['2026-12-07T09:00', '2026-12-21T09:00']);
  });

  it('keep their length when the event ends in another zone', () => {
    // A seven-hour flight, New York to London.
    const flight = ics(
      ...event(
        'DTSTART;TZID=America/New_York:20261207T180000',
        `DTEND;${LONDON}:20261208T060000`,
        'RRULE:FREQ=WEEKLY;COUNT=2',
        'SUMMARY:Flight',
      ),
    );
    const after = update(flight, { title: 'Flight (window seat)' }, '2026-12-14T23:00:00Z').ics;
    expect(occurrences(after).map((e) => [e.title, minutes(e)])).toEqual([
      ['Flight', 420],
      ['Flight (window seat)', 420],
    ]);
  });
});
