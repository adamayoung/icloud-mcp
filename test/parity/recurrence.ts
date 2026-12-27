import ICAL from 'ical.js';
import { z } from 'zod';
import { expandEvents, occurrenceAt } from '../../src/tools/calendar/events.js';
import type { End } from './protocol.js';

type IcalTime = InstanceType<typeof ICAL.Time>;

const limit = z.number().int().min(1).max(1000);
const RuleInput = z.object({ start: z.string(), rule: z.string(), limit });
const SeriesInput = z.object({ ics: z.string(), limit });
const ExpandInput = z.object({
  ics: z.string(),
  start: z.string(),
  end: z.string(),
  rangeTimeZone: z.string(),
  displayTimeZone: z.string().optional(),
});

const pad = (n: number, width = 2) => String(n).padStart(width, '0');

/** The wall clock in the time's own zone, with `Z` for UTC and just the date for a date. */
function wallClock(time: IcalTime): string {
  const date = `${pad(time.year, 4)}-${pad(time.month)}-${pad(time.day)}`;
  if (time.isDate) return date;
  const tzid = time.zone?.tzid;
  const utc = tzid === 'UTC' || tzid === 'Z' ? 'Z' : '';
  return `${date}T${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}${utc}`;
}

/** Take up to `max` items, noting whether the source finished, was cut short or threw. */
function collect<T>(max: number, start: () => () => T | null): { items: T[]; end: End } {
  const items: T[] = [];
  try {
    const next = start();
    while (items.length < max) {
      const item = next();
      if (item === null) return { items, end: 'complete' };
      items.push(item);
    }
    return { items, end: 'limit' };
  } catch {
    return { items, end: 'error' };
  }
}

/** `recur.rule`: ical.js's RRULE iterator on its own. */
export function recurRule(raw: unknown): { times: string[]; end: End } {
  const input = RuleInput.parse(raw);
  const { items, end } = collect(input.limit, () => {
    const iterator = ICAL.Recur.fromString(input.rule).iterator(
      ICAL.Time.fromString(input.start, null),
    );
    return () => {
      const time = iterator.next() as IcalTime | null;
      // The iterator reuses one Time, so it has to be read before the next step.
      return time ? wallClock(time) : null;
    };
  });
  return { times: items, end };
}

interface SeriesOccurrence {
  recurrenceId: string | null;
  start: string;
  end: string;
  /** SUMMARY of the VEVENT that won: the master, or an override. */
  title: string;
}

/** `recur.series`: a master with its RRULE, RDATE and EXDATE lines, and its overrides. */
export function recurSeries(raw: unknown): { occurrences: SeriesOccurrence[]; end: End } {
  const input = SeriesInput.parse(raw);
  const { items, end } = collect(input.limit, () => {
    const vevents = new ICAL.Component(ICAL.parse(input.ics) as unknown[]).getAllSubcomponents(
      'vevent',
    );
    const master = vevents.find((v) => !v.hasProperty('recurrence-id'));
    if (!master) throw new Error('The case has no master event');
    const series = new ICAL.Event(master, { exceptions: [] });
    for (const v of vevents) if (v.hasProperty('recurrence-id')) series.relateException(v);
    const iterator = series.iterator();
    return () => {
      const time = iterator.next() as IcalTime | null;
      if (!time) return null;
      const occurrence = occurrenceAt(series, time);
      return {
        recurrenceId: occurrence.recurrenceId && wallClock(occurrence.recurrenceId),
        start: wallClock(occurrence.start),
        end: wallClock(occurrence.end),
        title: occurrence.event.summary,
      };
    };
  });
  return { occurrences: items, end };
}

/** `calendar.expand`: what the calendar tools do with one `.ics` resource and a date range. */
export function calendarExpand(raw: unknown): { events: unknown[]; unreadable: unknown[] } {
  const input = ExpandInput.parse(raw);
  const unreadable: (string | null)[] = [];
  const events = expandEvents(
    input.ics,
    { id: 'home/event.ics', calendarId: 'home', calendarName: 'Home' },
    Date.parse(input.start),
    Date.parse(input.end),
    {
      rangeTimeZone: input.rangeTimeZone,
      displayTimeZone: input.displayTimeZone,
      onUnreadable: (title) => unreadable.push(title),
    },
  );
  return { events, unreadable };
}
