import { wallClockAt, zonedWallClockToEpoch } from './time.js';

const MINUTE_MS = 60_000;

export interface Interval {
  start: number;
  end: number;
}

export interface WorkingHours {
  /** Minutes after midnight, local time. */
  dayStart: number;
  /** Minutes after midnight, local time; 1440 means midnight at the end of the day. */
  dayEnd: number;
  /** Days of the week to look in, 0 = Sunday ... 6 = Saturday. */
  days: ReadonlySet<number>;
}

export interface FreeSlotQuery {
  rangeStart: number;
  rangeEnd: number;
  durationMs: number;
  timeZone: string;
  workingHours: WorkingHours;
  busy: Interval[];
  limit: number;
}

const HH_MM = /^(?:([01]\d|2[0-3]):([0-5]\d)|(24):(00))$/;

/** `"09:30"` -> 570. `"24:00"` is allowed as an end of day. Returns undefined if malformed. */
export function parseClockTime(value: string): number | undefined {
  const match = HH_MM.exec(value);
  if (!match) return undefined;
  const hours = Number(match[1] ?? match[3]);
  const minutes = Number(match[2] ?? match[4]);
  return hours * 60 + minutes;
}

/** Sort and merge overlapping or touching intervals. */
export function mergeIntervals(intervals: Interval[]): Interval[] {
  const sorted = intervals.filter((i) => i.end > i.start).sort((a, b) => a.start - b.start);
  const merged: Interval[] = [];
  for (const interval of sorted) {
    const last = merged.at(-1);
    if (last !== undefined && interval.start <= last.end) {
      last.end = Math.max(last.end, interval.end);
    } else {
      merged.push({ ...interval });
    }
  }
  return merged;
}

/** The working-hours windows inside the range, one per selected day, in `timeZone`. */
export function workingWindows(
  rangeStart: number,
  rangeEnd: number,
  timeZone: string,
  hours: WorkingHours,
): Interval[] {
  const first = wallClockAt(rangeStart, timeZone);
  const windows: Interval[] = [];
  // Walk calendar days in the zone; a date in UTC is only used to step days and get the weekday.
  for (let offset = 0; ; offset++) {
    const day = new Date(Date.UTC(first.year, first.month - 1, first.day + offset));
    const at = (minutes: number) =>
      zonedWallClockToEpoch(
        {
          year: day.getUTCFullYear(),
          month: day.getUTCMonth() + 1,
          day: day.getUTCDate(),
          hour: Math.floor(minutes / 60),
          minute: minutes % 60,
          second: 0,
        },
        timeZone,
      );
    const dayStart = at(0);
    if (dayStart >= rangeEnd) break;
    if (!hours.days.has(day.getUTCDay())) continue;
    const start = Math.max(at(hours.dayStart), rangeStart);
    const end = Math.min(at(hours.dayEnd), rangeEnd);
    if (end > start) windows.push({ start, end });
  }
  return windows;
}

/**
 * Free gaps of at least `durationMs` inside working hours, with busy time removed. Each slot is
 * the whole gap, not chopped into `durationMs` pieces, so callers can see how much room there is.
 */
export function findFreeSlots(query: FreeSlotQuery): { slots: Interval[]; truncated: boolean } {
  const busy = mergeIntervals(query.busy);
  const slots: Interval[] = [];
  const windows = workingWindows(
    query.rangeStart,
    query.rangeEnd,
    query.timeZone,
    query.workingHours,
  );
  for (const window of windows) {
    let cursor = window.start;
    for (const block of busy) {
      if (block.end <= cursor) continue;
      if (block.start >= window.end) break;
      if (block.start - cursor >= query.durationMs) {
        slots.push({ start: cursor, end: block.start });
      }
      cursor = Math.max(cursor, block.end);
    }
    if (window.end - cursor >= query.durationMs) slots.push({ start: cursor, end: window.end });
    if (slots.length > query.limit) return { slots: slots.slice(0, query.limit), truncated: true };
  }
  return { slots, truncated: false };
}

export const minutesBetween = (i: Interval) => Math.round((i.end - i.start) / MINUTE_MS);
