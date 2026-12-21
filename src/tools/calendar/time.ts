/**
 * Time zone helpers built on `Intl`, so we never depend on the host's local time zone.
 */

/** Wall-clock fields, with `month` counted from 1. */
export interface WallClock {
  year: number;
  month: number;
  day: number;
  hour: number;
  minute: number;
  second: number;
}

const formatters = new Map<string, Intl.DateTimeFormat>();

function formatterFor(timeZone: string): Intl.DateTimeFormat {
  let formatter = formatters.get(timeZone);
  if (formatter === undefined) {
    formatter = new Intl.DateTimeFormat('en-US', {
      timeZone,
      hourCycle: 'h23',
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit',
    });
    formatters.set(timeZone, formatter);
  }
  return formatter;
}

/** True if `timeZone` is an IANA zone (or `UTC`) that this runtime knows. */
export function isValidTimeZone(timeZone: string): boolean {
  if (timeZone.trim() === '') return false;
  try {
    formatterFor(timeZone);
    return true;
  } catch {
    return false;
  }
}

/** The wall clock in `timeZone` at the instant `epochMs`. */
export function wallClockAt(epochMs: number, timeZone: string): WallClock {
  const parts: Partial<Record<Intl.DateTimeFormatPartTypes, number>> = {};
  for (const part of formatterFor(timeZone).formatToParts(new Date(epochMs))) {
    if (part.type !== 'literal') parts[part.type] = Number(part.value);
  }
  return {
    year: parts.year ?? 0,
    month: parts.month ?? 1,
    day: parts.day ?? 1,
    hour: parts.hour ?? 0,
    minute: parts.minute ?? 0,
    second: parts.second ?? 0,
  };
}

function wallClockAsUtcMs(w: WallClock): number {
  return Date.UTC(w.year, w.month - 1, w.day, w.hour, w.minute, w.second);
}

/** Offset of `timeZone` from UTC at `epochMs`, in minutes (east positive). */
export function offsetMinutes(epochMs: number, timeZone: string): number {
  const wholeSecond = Math.floor(epochMs / 1000) * 1000;
  return Math.round((wallClockAsUtcMs(wallClockAt(wholeSecond, timeZone)) - wholeSecond) / 60_000);
}

/**
 * The instant at which the wall clock in `timeZone` reads `wall`. In an overlap the earlier instant
 * wins; in a DST gap the offset from before the gap is used (so 01:30 becomes 02:30), matching
 * RFC 5545 section 3.3.5.
 */
export function zonedWallClockToEpoch(wall: WallClock, timeZone: string): number {
  const naive = wallClockAsUtcMs(wall);
  const before = offsetMinutes(naive - 12 * 3_600_000, timeZone);
  const after = offsetMinutes(naive + 12 * 3_600_000, timeZone);
  const candidates = [...new Set([before, after])]
    .map((offset) => naive - offset * 60_000)
    .filter((epoch) => wallClockAsUtcMs(wallClockAt(epoch, timeZone)) === naive);
  return candidates.length > 0 ? Math.min(...candidates) : naive - before * 60_000;
}

/** True if the fields name a real calendar date and time. */
function isRealWallClock(w: WallClock): boolean {
  const d = new Date(wallClockAsUtcMs(w));
  return (
    d.getUTCFullYear() === w.year &&
    d.getUTCMonth() === w.month - 1 &&
    d.getUTCDate() === w.day &&
    w.hour < 24 &&
    w.minute < 60 &&
    w.second < 60
  );
}

const pad = (n: number, width = 2) => String(Math.abs(n)).padStart(width, '0');

/** `YYYY-MM-DD` */
export function formatDate(w: Pick<WallClock, 'year' | 'month' | 'day'>): string {
  return `${pad(w.year, 4)}-${pad(w.month)}-${pad(w.day)}`;
}

function formatWallClock(w: WallClock): string {
  return `${formatDate(w)}T${pad(w.hour)}:${pad(w.minute)}:${pad(w.second)}`;
}

/** ISO 8601 with the numeric offset of `timeZone` at that instant, e.g. `2026-12-03T09:00:00+01:00`. */
export function formatInstant(epochMs: number, timeZone: string): string {
  return formatWithOffset(wallClockAt(epochMs, timeZone), epochMs);
}

/** The wall clock `w` at the instant `epochMs`, with the offset between them. */
export function formatWithOffset(w: WallClock, epochMs: number): string {
  const wholeSecond = Math.floor(epochMs / 1000) * 1000;
  const offset = Math.round((wallClockAsUtcMs(w) - wholeSecond) / 60_000);
  const sign = offset < 0 ? '-' : '+';
  return `${formatWallClock(w)}${sign}${pad(Math.trunc(offset / 60))}:${pad(offset % 60)}`;
}

/** A time with no zone at all ("floating" in iCalendar), e.g. `2026-12-03T09:00:00`. */
export function formatFloating(w: WallClock): string {
  return formatWallClock(w);
}

/** CalDAV `time-range` format: `20261203T090000Z`. */
export function toCalDavUtc(epochMs: number): string {
  return new Date(epochMs)
    .toISOString()
    .replace(/[-:]/g, '')
    .replace(/\.\d{3}/, '');
}

const DATE_ONLY = /^(\d{4})-(\d{2})-(\d{2})$/;
const HAS_ZONE = /(Z|[+-]\d{2}:?\d{2})$/i;

/**
 * Parse a tool argument: an ISO 8601 date (`2026-12-03`, start of that day) or date-time. A date or
 * a date-time without an offset is read in `timeZone`. Returns epoch milliseconds, or `undefined`.
 */
export function parseInstant(value: string, timeZone: string): number | undefined {
  const trimmed = value.trim();
  const dateOnly = DATE_ONLY.exec(trimmed);
  if (dateOnly) {
    const [, y, m, d] = dateOnly;
    const w = { year: Number(y), month: Number(m), day: Number(d), hour: 0, minute: 0, second: 0 };
    return isRealWallClock(w) ? zonedWallClockToEpoch(w, timeZone) : undefined;
  }
  const local = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?$/.exec(trimmed);
  if (local) {
    const [, y, mo, d, h, mi, s] = local;
    const w = {
      year: Number(y),
      month: Number(mo),
      day: Number(d),
      hour: Number(h),
      minute: Number(mi),
      second: Number(s ?? 0),
    };
    return isRealWallClock(w) ? zonedWallClockToEpoch(w, timeZone) : undefined;
  }
  if (!HAS_ZONE.test(trimmed) || !trimmed.includes('T')) return undefined;
  const epoch = Date.parse(trimmed);
  return Number.isNaN(epoch) ? undefined : epoch;
}
