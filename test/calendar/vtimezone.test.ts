import { describe, expect, it } from 'vitest';
import { expandEvents } from '../../src/tools/calendar/events.js';
import { vtimezoneLines } from '../../src/tools/calendar/vtimezone.js';

/** A weekly 09:00 event in `zone` with the generated VTIMEZONE, expanded over `start`..`end`. */
function weeklyAtNine(zone: string, firstDay: string, start: string, end: string) {
  const year = Number(firstDay.slice(0, 4));
  const ics = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    ...vtimezoneLines(zone, year, year + 10),
    'BEGIN:VEVENT',
    'UID:tz-test',
    'DTSTAMP:20261101T000000Z',
    `DTSTART;TZID=${zone}:${firstDay.replace(/-/g, '')}T090000`,
    `DTEND;TZID=${zone}:${firstDay.replace(/-/g, '')}T100000`,
    'RRULE:FREQ=WEEKLY',
    'SUMMARY:Weekly',
    'END:VEVENT',
    'END:VCALENDAR',
  ].join('\r\n');
  return expandEvents(
    ics,
    { id: 'c/e.ics', calendarId: 'c', calendarName: null },
    Date.parse(start),
    Date.parse(end),
    { rangeTimeZone: 'UTC' },
  ).map((e) => new Date(e.startEpoch).toISOString());
}

describe('vtimezoneLines', () => {
  it('writes Europe/London as yearly last-Sunday rules', () => {
    const lines = vtimezoneLines('Europe/London', 2026, 2026);
    expect(lines).toEqual([
      'BEGIN:VTIMEZONE',
      'TZID:Europe/London',
      'BEGIN:DAYLIGHT',
      'TZOFFSETFROM:+0000',
      'TZOFFSETTO:+0100',
      'DTSTART:20250330T010000',
      'RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU',
      'END:DAYLIGHT',
      'BEGIN:STANDARD',
      'TZOFFSETFROM:+0100',
      'TZOFFSETTO:+0000',
      'DTSTART:20251026T020000',
      'RRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU',
      'END:STANDARD',
      'END:VTIMEZONE',
    ]);
  });

  it('writes America/New_York as second and first Sunday rules', () => {
    const lines = vtimezoneLines('America/New_York', 2026, 2026);
    expect(lines).toContain('RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU');
    expect(lines).toContain('RRULE:FREQ=YEARLY;BYMONTH=11;BYDAY=1SU');
  });

  it('writes a single observance for a zone without DST', () => {
    expect(vtimezoneLines('Asia/Tokyo', 2026, 2026)).toEqual([
      'BEGIN:VTIMEZONE',
      'TZID:Asia/Tokyo',
      'BEGIN:STANDARD',
      'TZOFFSETFROM:+0900',
      'TZOFFSETTO:+0900',
      'DTSTART:19700101T000000',
      'END:STANDARD',
      'END:VTIMEZONE',
    ]);
  });

  it('keeps a London weekly meeting at 09:00 local across the clock change', () => {
    expect(weeklyAtNine('Europe/London', '2027-03-15', '2027-03-15', '2027-04-06')).toEqual([
      '2027-03-15T09:00:00.000Z',
      '2027-03-22T09:00:00.000Z',
      '2027-03-29T08:00:00.000Z',
      '2027-04-05T08:00:00.000Z',
    ]);
  });

  it('follows southern-hemisphere rules (Sydney) years later', () => {
    // AEDT (+11) until the first Sunday of April, then AEST (+10).
    expect(weeklyAtNine('Australia/Sydney', '2026-12-28', '2030-03-24', '2030-04-15')).toEqual([
      '2030-03-24T22:00:00.000Z',
      '2030-03-31T22:00:00.000Z',
      '2030-04-07T23:00:00.000Z',
      '2030-04-14T23:00:00.000Z',
    ]);
  });

  it('lists transitions for a zone without a yearly rule', () => {
    // Morocco moves its clocks around Ramadan, which follows the lunar calendar.
    const lines = vtimezoneLines('Africa/Casablanca', 2026, 2027);
    expect(lines.some((l) => l.startsWith('RDATE:'))).toBe(true);
    expect(lines.some((l) => l.startsWith('RRULE:'))).toBe(false);
    const hours = weeklyAtNine('Africa/Casablanca', '2026-01-05', '2026-01-05', '2026-01-06');
    expect(hours).toEqual(['2026-01-05T08:00:00.000Z']);
  });
});
