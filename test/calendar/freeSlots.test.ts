import { describe, expect, it } from 'vitest';
import {
  findFreeSlots,
  mergeIntervals,
  parseClockTime,
  workingWindows,
  type WorkingHours,
} from '../../src/tools/calendar/freeSlots.js';

const at = (iso: string) => Date.parse(iso);
const iso = (epoch: number) => new Date(epoch).toISOString();
const weekdays: WorkingHours = {
  dayStart: 9 * 60,
  dayEnd: 17 * 60,
  days: new Set([1, 2, 3, 4, 5]),
};

describe('parseClockTime', () => {
  it.each([
    ['00:00', 0],
    ['09:30', 570],
    ['23:59', 1439],
    ['24:00', 1440],
  ])('parses %s', (value, minutes) => expect(parseClockTime(value)).toBe(minutes));

  it.each(['9:00', '24:01', '12:60', 'noon', ''])('rejects %s', (value) =>
    expect(parseClockTime(value)).toBeUndefined(),
  );
});

describe('mergeIntervals', () => {
  it('merges overlapping and touching intervals and drops empty ones', () => {
    expect(
      mergeIntervals([
        { start: 5, end: 7 },
        { start: 1, end: 3 },
        { start: 3, end: 4 },
        { start: 6, end: 9 },
        { start: 8, end: 8 },
      ]),
    ).toEqual([
      { start: 1, end: 4 },
      { start: 5, end: 9 },
    ]);
  });
});

describe('workingWindows', () => {
  it('uses local working hours on chosen days and clips to the range', () => {
    const windows = workingWindows(
      at('2026-12-04T12:00:00Z'), // Friday
      at('2026-12-08T10:00:00Z'), // Tuesday
      'Europe/London',
      weekdays,
    );
    expect(windows.map((w) => [iso(w.start), iso(w.end)])).toEqual([
      ['2026-12-04T12:00:00.000Z', '2026-12-04T17:00:00.000Z'],
      ['2026-12-07T09:00:00.000Z', '2026-12-07T17:00:00.000Z'],
      ['2026-12-08T09:00:00.000Z', '2026-12-08T10:00:00.000Z'],
    ]);
  });

  it('follows the zone across a DST change', () => {
    const allDay: WorkingHours = {
      dayStart: 0,
      dayEnd: 1440,
      days: new Set([0, 1, 2, 3, 4, 5, 6]),
    };
    // London springs forward on Sunday 29 March 2026, so that day is 23 hours long.
    const [sunday, monday] = workingWindows(
      at('2026-03-29T00:00:00Z'),
      at('2026-03-30T23:00:00Z'),
      'Europe/London',
      allDay,
    );
    expect([iso(sunday!.start), iso(sunday!.end)]).toEqual([
      '2026-03-29T00:00:00.000Z',
      '2026-03-29T23:00:00.000Z',
    ]);
    expect(iso(monday!.start)).toBe('2026-03-29T23:00:00.000Z');
  });

  it('reads working hours in the given zone', () => {
    const [window] = workingWindows(
      at('2026-12-03T00:00:00Z'),
      at('2026-12-04T00:00:00Z'),
      'America/New_York',
      weekdays,
    );
    expect(iso(window!.start)).toBe('2026-12-03T14:00:00.000Z');
  });
});

describe('findFreeSlots', () => {
  const base = {
    rangeStart: at('2026-12-07T00:00:00Z'),
    rangeEnd: at('2026-12-08T00:00:00Z'),
    timeZone: 'UTC',
    workingHours: weekdays,
    limit: 50,
  };

  it('returns whole gaps at least as long as the duration', () => {
    const { slots, truncated } = findFreeSlots({
      ...base,
      durationMs: 30 * 60_000,
      busy: [
        { start: at('2026-12-07T09:20:00Z'), end: at('2026-12-07T10:00:00Z') },
        { start: at('2026-12-07T08:00:00Z'), end: at('2026-12-07T09:00:00Z') },
        { start: at('2026-12-07T12:00:00Z'), end: at('2026-12-07T13:00:00Z') },
        { start: at('2026-12-07T12:30:00Z'), end: at('2026-12-07T13:15:00Z') },
        { start: at('2026-12-07T16:45:00Z'), end: at('2026-12-07T18:00:00Z') },
      ],
    });
    expect(truncated).toBe(false);
    expect(slots.map((s) => [iso(s.start), iso(s.end)])).toEqual([
      ['2026-12-07T10:00:00.000Z', '2026-12-07T12:00:00.000Z'],
      ['2026-12-07T13:15:00.000Z', '2026-12-07T16:45:00.000Z'],
    ]);
  });

  it('returns nothing when the day is fully booked', () => {
    const { slots } = findFreeSlots({
      ...base,
      durationMs: 15 * 60_000,
      busy: [{ start: at('2026-12-07T00:00:00Z'), end: at('2026-12-08T00:00:00Z') }],
    });
    expect(slots).toEqual([]);
  });

  it('stops at the limit', () => {
    const { slots, truncated } = findFreeSlots({
      ...base,
      rangeEnd: at('2026-12-12T00:00:00Z'),
      durationMs: 60 * 60_000,
      busy: [],
      limit: 3,
    });
    expect(slots).toHaveLength(3);
    expect(truncated).toBe(true);
  });
});
