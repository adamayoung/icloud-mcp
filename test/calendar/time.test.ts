import { describe, expect, it } from 'vitest';
import {
  formatInstant,
  isValidTimeZone,
  parseInstant,
  toCalDavUtc,
  zonedWallClockToEpoch,
} from '../../src/tools/calendar/time.js';

const wall = (iso: string) => {
  const [d, t = '00:00:00'] = iso.split('T');
  const [year, month, day] = d!.split('-').map(Number);
  const [hour, minute, second] = t.split(':').map(Number);
  return { year: year!, month: month!, day: day!, hour: hour!, minute: minute!, second: second! };
};

describe('time helpers', () => {
  it('validates IANA zones', () => {
    expect(isValidTimeZone('Europe/London')).toBe(true);
    expect(isValidTimeZone('UTC')).toBe(true);
    expect(isValidTimeZone('Mars/Olympus')).toBe(false);
    expect(isValidTimeZone('')).toBe(false);
  });

  it('formats an instant with the zone offset', () => {
    const epoch = Date.parse('2026-07-01T12:00:00Z');
    expect(formatInstant(epoch, 'Europe/London')).toBe('2026-07-01T13:00:00+01:00');
    expect(formatInstant(epoch, 'America/New_York')).toBe('2026-07-01T08:00:00-04:00');
    expect(formatInstant(epoch, 'Asia/Kolkata')).toBe('2026-07-01T17:30:00+05:30');
    expect(formatInstant(epoch, 'UTC')).toBe('2026-07-01T12:00:00+00:00');
  });

  it('converts wall clock to an instant, across DST', () => {
    expect(zonedWallClockToEpoch(wall('2026-01-15T09:00:00'), 'Europe/London')).toBe(
      Date.parse('2026-01-15T09:00:00Z'),
    );
    expect(zonedWallClockToEpoch(wall('2026-07-15T09:00:00'), 'Europe/London')).toBe(
      Date.parse('2026-07-15T08:00:00Z'),
    );
    // Ambiguous 01:30 on the October changeover: the earlier (BST) instant wins.
    expect(zonedWallClockToEpoch(wall('2026-10-25T01:30:00'), 'Europe/London')).toBe(
      Date.parse('2026-10-25T00:30:00Z'),
    );
    // Non-existent 01:30 on the March changeover is read with the pre-gap offset (02:30 BST).
    expect(zonedWallClockToEpoch(wall('2026-03-29T01:30:00'), 'Europe/London')).toBe(
      Date.parse('2026-03-29T01:30:00Z'),
    );
  });

  it('parses tool arguments', () => {
    expect(parseInstant('2026-12-03', 'UTC')).toBe(Date.parse('2026-12-03T00:00:00Z'));
    expect(parseInstant('2026-12-03', 'America/New_York')).toBe(Date.parse('2026-12-03T05:00:00Z'));
    expect(parseInstant('2026-12-03T09:30', 'Europe/Paris')).toBe(
      Date.parse('2026-12-03T08:30:00Z'),
    );
    expect(parseInstant('2026-12-03T09:30:00Z', 'Europe/Paris')).toBe(
      Date.parse('2026-12-03T09:30:00Z'),
    );
    expect(parseInstant('2026-12-03T09:30:00-08:00', 'UTC')).toBe(
      Date.parse('2026-12-03T17:30:00Z'),
    );
    expect(parseInstant('next tuesday', 'UTC')).toBeUndefined();
    expect(parseInstant('2026-13-45', 'UTC')).toBeUndefined();
    expect(parseInstant('2026-02-30T10:00', 'UTC')).toBeUndefined();
  });

  it('formats CalDAV time-range values', () => {
    expect(toCalDavUtc(Date.parse('2026-12-03T09:30:15.250Z'))).toBe('20261203T093015Z');
  });
});
