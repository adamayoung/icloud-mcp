import { describe, expect, it } from 'vitest';
import { newEventIcs, updatedEventIcs } from '../../src/tools/calendar/edit.js';
import { expandEvents, findEvent } from '../../src/tools/calendar/events.js';

const source = { id: 'home/x.ics', calendarId: 'home', calendarName: 'Home' };
const now = new Date('2026-12-03T12:00:00Z');

const ics = (rule: string, ...before: string[]) =>
  [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    ...before,
    'BEGIN:VEVENT',
    'UID:odd-1',
    'DTSTAMP:20261101T000000Z',
    `DTSTART${before.length > 0 ? ';TZID=Odd' : ''}:20260105T090000${before.length > 0 ? '' : 'Z'}`,
    ...(rule === '' ? [] : [`RRULE:${rule}`]),
    'SUMMARY:Odd',
    'END:VEVENT',
    'END:VCALENDAR',
  ].join('\r\n');

const starts = (text: string, from = '2026-01-01', to = '2027-01-01') =>
  expandEvents(text, source, Date.parse(from), Date.parse(to), { rangeTimeZone: 'UTC' }).map((e) =>
    e.event.start.slice(0, 10),
  );

// Without the limit each of these never returns, so a failure shows up as a hung test run.
describe('rules that can never happen', () => {
  it.each([
    'FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30',
    'FREQ=WEEKLY;BYMONTH=2;BYWEEKNO=30',
    'FREQ=HOURLY;BYMONTH=2;BYMONTHDAY=30',
    'FREQ=SECONDLY;BYMONTH=2;BYMONTHDAY=30',
  ])('%s shows the event once and ends', (rule) => {
    expect(starts(ics(rule))).toEqual(['2026-01-05']);
  });

  it('can still be opened, by itself or by an occurrence it does not have', () => {
    const text = ics('FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30');
    expect(findEvent(text, source, undefined, { rangeTimeZone: 'UTC' })?.title).toBe('Odd');
    expect(findEvent(text, source, '2026-02-01T09:00:00Z', { rangeTimeZone: 'UTC' })).toBeNull();
  });

  it('can be created and edited without hanging', () => {
    const text = newEventIcs(
      {
        title: 'Odd',
        start: '2026-01-05T09:00:00Z',
        recurrenceRule: 'FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30',
      },
      { uid: 'odd-2', now, defaultZone: 'UTC' },
    );
    expect(starts(text)).toEqual(['2026-01-05']);
    const current = findEvent(text, source, undefined, { rangeTimeZone: 'UTC' });
    if (!current) throw new Error('no such event');
    const { ics: moved } = updatedEventIcs(
      text,
      { start: '2026-01-05T11:00:00Z' },
      { recurrenceId: undefined, floatingZone: 'UTC', defaultZone: 'UTC', current, now },
    );
    expect(moved).toContain('T110000');
    expect(starts(moved)).toEqual(['2026-01-05']);
  });

  it('ends in a VTIMEZONE too', () => {
    const zone = [
      'BEGIN:VTIMEZONE',
      'TZID:Odd',
      'BEGIN:STANDARD',
      'TZOFFSETFROM:+0100',
      'TZOFFSETTO:+0000',
      'DTSTART:20200101T000000',
      'RRULE:FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30',
      'END:STANDARD',
      'END:VTIMEZONE',
    ];
    expect(starts(ics('', ...zone))).toEqual(['2026-01-05']);
  });
});

describe('series with no usable start', () => {
  const rule = 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR';

  it('reports a series without DTSTART as unreadable instead of starting it in the year 0', () => {
    const text = ics(rule).replace(/^DTSTART.*\r\n/m, '');
    const unreadable: (string | null)[] = [];
    const events = expandEvents(text, source, Date.parse('2026-01-01'), Date.parse('2026-02-01'), {
      rangeTimeZone: 'UTC',
      onUnreadable: (title) => unreadable.push(title),
    });
    expect(events).toEqual([]);
    expect(unreadable).toEqual(['Odd']);
    const utc = { rangeTimeZone: 'UTC' };
    expect(findEvent(text, source, '2026-01-05T09:00:00Z', utc)).toBeNull();
  });

  it('gives up on a series from the first century, whose dates ical.js misreads', () => {
    expect(starts(ics(rule).replace('20260105T', '00500103T'))).toEqual([]);
  });
});

describe('rules that are only rare', () => {
  it('still finds a 29 February on a Friday, 28 years on', () => {
    const rule = 'FREQ=DAILY;BYMONTH=2;BYMONTHDAY=29;BYDAY=FR';
    expect(starts(ics(rule), '2026-02-01', '2060-01-01')).toEqual(['2036-02-29']);
  });
});
