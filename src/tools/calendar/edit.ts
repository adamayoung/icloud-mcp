import ICAL from 'ical.js';
import { SERVER_NAME, SERVER_VERSION } from '../../version.js';
import {
  declaredZone,
  formatRecurrenceId,
  MAX_RECURRENCE_STEPS,
  occurrenceAt,
  parseCalendarObject,
  type Alarm,
  type EventDetail,
} from './events.js';
import { isValidTimeZone, parseInstant, wallClockAt, zonedWallClockToEpoch } from './time.js';
import { vtimezoneLines } from './vtimezone.js';

/**
 * Builds and edits iCalendar resources for the calendar write tools. Everything here is pure: it
 * turns the current `.ics` text plus the caller's changes into the new `.ics` text, and the tools
 * PUT it only from a confirmed commit.
 */

type IcalTime = InstanceType<typeof ICAL.Time>;
type IcalComponent = InstanceType<typeof ICAL.Component>;
type IcalRecur = InstanceType<typeof ICAL.Recur>;

/** A change the caller asked for that can't be made. The message is safe to show. */
export class CalendarEditError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'CalendarEditError';
  }
}

/** What the caller can set on an event. Absent means "leave as is"; null clears. */
export interface EventFields {
  title?: string;
  start?: string;
  end?: string;
  allDay?: boolean;
  timeZone?: string;
  location?: string | null;
  description?: string | null;
  availability?: 'busy' | 'free';
  alarmMinutesBefore?: number[];
  recurrenceRule?: string | null;
}

/** The parts of an event a write can change, as shown in previews. */
export interface EventView {
  title: string | null;
  start: string;
  end: string;
  allDay: boolean;
  timeZone: string | null;
  location: string | null;
  description: string | null;
  availability: 'busy' | 'free';
  alarms: Alarm[];
  recurrenceRule: string | null;
}

export function viewOf(event: EventDetail): EventView {
  return {
    title: event.title,
    start: event.start,
    end: event.end,
    allDay: event.allDay,
    timeZone: event.timeZone,
    location: event.location,
    description: event.description,
    availability: event.availability,
    alarms: event.alarms,
    recurrenceRule: event.recurrenceRule,
  };
}

/** `{ field: { from, to } }` for every field that differs. */
export function changesBetween(before: EventView, after: EventView) {
  const changes: Record<string, { from: unknown; to: unknown }> = {};
  for (const key of Object.keys(after) as (keyof EventView)[]) {
    if (JSON.stringify(before[key]) !== JSON.stringify(after[key])) {
      changes[key] = { from: before[key], to: after[key] };
    }
  }
  return changes;
}

const ALLOWED_FREQ = new Set(['DAILY', 'WEEKLY', 'MONTHLY', 'YEARLY']);

/** Parse a caller's RRULE, e.g. `FREQ=WEEKLY;BYDAY=MO`. Only daily and slower rules. */
export function parseRecurrenceRule(rule: string): IcalRecur {
  const value = rule.trim().replace(/^RRULE:/i, '');
  const invalid = new CalendarEditError(
    `recurrenceRule must be an iCalendar RRULE such as FREQ=WEEKLY;BYDAY=MO, not "${rule}"`,
  );
  if (!/^[A-Z0-9=;,+-]+$/i.test(value)) throw invalid;
  let recur: IcalRecur;
  try {
    recur = ICAL.Recur.fromString(value);
  } catch {
    throw invalid;
  }
  if (!recur.freq || !ALLOWED_FREQ.has(recur.freq)) {
    throw new CalendarEditError('recurrenceRule must repeat DAILY, WEEKLY, MONTHLY or YEARLY');
  }
  return recur;
}

// ---- Times ----

interface DateParts {
  year: number;
  month: number;
  day: number;
}

/** New start and end for an event: dates for all-day, instants plus a zone otherwise. */
type Times =
  | { allDay: true; start: DateParts; end: DateParts }
  | { allDay: false; zone: string; start: number; end: number };

const DATE_ONLY = /^(\d{4})-(\d{2})-(\d{2})$/;
const HOUR_MS = 60 * 60 * 1000;

function parseDate(value: string): DateParts | undefined {
  const match = DATE_ONLY.exec(value.trim());
  if (!match) return undefined;
  const [year, month, day] = [Number(match[1]), Number(match[2]), Number(match[3])];
  const d = new Date(Date.UTC(year, month - 1, day));
  return d.getUTCFullYear() === year && d.getUTCMonth() === month - 1 && d.getUTCDate() === day
    ? { year, month, day }
    : undefined;
}

const dayNumber = (d: DateParts) => Date.UTC(d.year, d.month - 1, d.day) / (24 * HOUR_MS);

function addDays(d: DateParts, days: number): DateParts {
  const date = new Date(Date.UTC(d.year, d.month - 1, d.day + days));
  return { year: date.getUTCFullYear(), month: date.getUTCMonth() + 1, day: date.getUTCDate() };
}

/**
 * The current times of an event, read from its detail. `zone` reads a floating time (or one in a
 * zone that isn't IANA, which the read tools also show as a wall clock without an offset).
 */
function currentTimes(event: EventDetail, zone: string): Times {
  if (event.allDay) {
    const start = parseDate(event.start);
    const end = parseDate(event.end);
    if (!start || !end) throw new CalendarEditError('Could not read the event’s current dates');
    return { allDay: true, start, end };
  }
  const start = parseInstant(event.start, zone);
  const end = parseInstant(event.end, zone);
  if (start === undefined || end === undefined) {
    throw new CalendarEditError('Could not read the event’s current times');
  }
  return { allDay: false, zone, start, end };
}

/**
 * Work out an event's new times from the caller's fields and, when updating, its current times.
 * A missing end keeps the current length (one day or one hour for a new event).
 */
function resolveTimes(
  fields: EventFields,
  current: { times: Times; zone: string | null } | undefined,
  defaultZone: string,
): Times {
  const allDay =
    fields.allDay ??
    (fields.start !== undefined && DATE_ONLY.test(fields.start.trim())
      ? (current?.times.allDay ?? true)
      : (current?.times.allDay ?? false));
  if (current && allDay !== current.times.allDay && fields.start === undefined) {
    throw new CalendarEditError('Pass start (and end) when switching between all-day and timed');
  }

  if (allDay) {
    const dateError = new CalendarEditError(
      'All-day events take dates (YYYY-MM-DD) for start and end; end is the day after the last day',
    );
    const now = current?.times.allDay ? current.times : undefined;
    const start = fields.start === undefined ? now?.start : parseDate(fields.start);
    if (!start) throw dateError;
    let end: DateParts | undefined;
    if (fields.end !== undefined) end = parseDate(fields.end);
    else end = addDays(start, now ? dayNumber(now.end) - dayNumber(now.start) : 1);
    if (!end) throw dateError;
    if (dayNumber(end) <= dayNumber(start)) {
      throw new CalendarEditError('end must be after start (for all-day events, the day after)');
    }
    return { allDay: true, start, end };
  }

  const zone = fields.timeZone ?? current?.zone ?? defaultZone;
  const now = current?.times.allDay === false ? current.times : undefined;
  const timeError = new CalendarEditError(
    'start and end must be ISO 8601 date-times such as 2026-12-03T09:00 (read in timeZone), ' +
      'optionally with Z or an offset',
  );
  const start = fields.start === undefined ? now?.start : parseInstant(fields.start, zone);
  if (start === undefined) throw timeError;
  let end: number | undefined;
  if (fields.end !== undefined) end = parseInstant(fields.end, zone);
  else end = start + (now ? now.end - now.start : HOUR_MS);
  if (end === undefined) throw timeError;
  if (end <= start) throw new CalendarEditError('end must be after start');
  return { allDay: false, zone, start, end };
}

function dateTime(epoch: number, zone: string): IcalTime {
  const w = wallClockAt(epoch, zone);
  const time = ICAL.Time.fromData({
    year: w.year,
    month: w.month,
    day: w.day,
    hour: w.hour,
    minute: w.minute,
    second: w.second,
    isDate: false,
  });
  if (zone === 'UTC') time.zone = ICAL.Timezone.utcTimezone;
  return time;
}

const dateValue = (d: DateParts) =>
  ICAL.Time.fromData({ year: d.year, month: d.month, day: d.day, isDate: true });

/** Replace a date or date-time property, with TZID when the time is in a named zone. */
function setTime(component: IcalComponent, name: string, time: IcalTime, tzid: string | null) {
  component.removeAllProperties(name);
  const property = new ICAL.Property(name, component);
  if (tzid !== null && !time.isDate) property.setParameter('tzid', tzid);
  property.setValue(time);
  component.addProperty(property);
}

/** Make sure `calendar` has a VTIMEZONE for `zone`. `serialize` puts it ahead of the events. */
function ensureTimeZone(calendar: IcalComponent, zone: string, fromYear: number, toYear: number) {
  const exists = calendar
    .getAllSubcomponents('vtimezone')
    .some((tz) => tz.getFirstPropertyValue('tzid') === zone);
  if (exists) return;
  const text = ['BEGIN:VCALENDAR', ...vtimezoneLines(zone, fromYear, toYear), 'END:VCALENDAR'];
  const vtimezone = new ICAL.Component(
    ICAL.parse(text.join('\r\n')) as unknown[],
  ).getFirstSubcomponent('vtimezone');
  if (vtimezone) calendar.addSubcomponent(vtimezone);
}

/** How many years ahead a new zone's VTIMEZONE must cover for a recurring event. */
const RECURRING_YEARS = 10;

function writeTimes(
  calendar: IcalComponent,
  component: IcalComponent,
  times: Times,
  recurring: boolean,
) {
  component.removeAllProperties('duration');
  if (times.allDay) {
    setTime(component, 'dtstart', dateValue(times.start), null);
    setTime(component, 'dtend', dateValue(times.end), null);
    return;
  }
  const tzid = times.zone === 'UTC' ? null : times.zone;
  if (tzid !== null) {
    const fromYear = new Date(times.start).getUTCFullYear();
    const toYear = new Date(times.end).getUTCFullYear() + (recurring ? RECURRING_YEARS : 0);
    ensureTimeZone(calendar, tzid, fromYear, toYear);
  }
  setTime(component, 'dtstart', dateTime(times.start, times.zone), tzid);
  setTime(component, 'dtend', dateTime(times.end, times.zone), tzid);
}

/** The calendar as iCalendar text, time zones first as clients expect. */
function serialize(calendar: IcalComponent): string {
  const jcal = JSON.parse(JSON.stringify(calendar.toJSON())) as [string, unknown[], unknown[][]];
  const isZone = (c: unknown[]) => c[0] === 'vtimezone';
  jcal[2] = [...jcal[2].filter(isZone), ...jcal[2].filter((c) => !isZone(c))];
  return ICAL.stringify(jcal);
}

// ---- Other fields ----

function setText(component: IcalComponent, name: string, value: string | null) {
  component.removeAllProperties(name);
  if (value !== null && value !== '') component.addPropertyWithValue(name, value);
}

function setAlarms(component: IcalComponent, minutesBefore: number[]) {
  component.removeAllSubcomponents('valarm');
  for (const minutes of [...new Set(minutesBefore)].sort((a, b) => a - b)) {
    const alarm = new ICAL.Component('valarm');
    alarm.addPropertyWithValue('action', 'DISPLAY');
    alarm.addPropertyWithValue('description', 'Reminder');
    alarm.addPropertyWithValue('trigger', ICAL.Duration.fromSeconds(-minutes * 60));
    component.addSubcomponent(alarm);
  }
}

function applyFields(component: IcalComponent, fields: EventFields) {
  if (fields.title !== undefined) setText(component, 'summary', fields.title);
  if (fields.location !== undefined) {
    setText(component, 'location', fields.location);
    // Apple keeps a map pin next to LOCATION; a stale one would show the old place.
    component.removeAllProperties('x-apple-structured-location');
  }
  if (fields.description !== undefined) setText(component, 'description', fields.description);
  if (fields.availability !== undefined) {
    component.removeAllProperties('transp');
    component.addPropertyWithValue(
      'transp',
      fields.availability === 'free' ? 'TRANSPARENT' : 'OPAQUE',
    );
  }
  if (fields.alarmMinutesBefore !== undefined) setAlarms(component, fields.alarmMinutesBefore);
}

/** DTSTAMP and LAST-MODIFIED now, and SEQUENCE up by one so attendees' copies update. */
function stamp(component: IcalComponent, now: Date, bumpSequence: boolean) {
  const utc = ICAL.Time.fromJSDate(now, true);
  component.updatePropertyWithValue('dtstamp', utc);
  component.updatePropertyWithValue('last-modified', utc.clone());
  if (bumpSequence) {
    const sequence = Number(component.getFirstPropertyValue('sequence') ?? 0);
    component.updatePropertyWithValue('sequence', Number.isFinite(sequence) ? sequence + 1 : 1);
  }
}

// ---- Creating ----

export interface NewEvent extends EventFields {
  title: string;
  start: string;
}

/** A new VCALENDAR holding one VEVENT. */
export function newEventIcs(
  fields: NewEvent,
  options: { uid: string; now: Date; defaultZone: string },
): string {
  const recur =
    fields.recurrenceRule === undefined || fields.recurrenceRule === null
      ? null
      : parseRecurrenceRule(fields.recurrenceRule);
  const times = resolveTimes(fields, undefined, options.defaultZone);

  const calendar = new ICAL.Component('vcalendar');
  calendar.addPropertyWithValue('version', '2.0');
  calendar.addPropertyWithValue('prodid', `-//${SERVER_NAME}//${SERVER_VERSION}//EN`);
  calendar.addPropertyWithValue('calscale', 'GREGORIAN');
  const event = new ICAL.Component('vevent');
  calendar.addSubcomponent(event);
  event.addPropertyWithValue('uid', options.uid);
  const now = ICAL.Time.fromJSDate(options.now, true);
  event.addPropertyWithValue('dtstamp', now);
  event.addPropertyWithValue('created', now.clone());
  event.addPropertyWithValue('last-modified', now.clone());
  event.addPropertyWithValue('sequence', 0);
  writeTimes(calendar, event, times, recur !== null);
  applyFields(event, {
    ...fields,
    availability: fields.availability ?? (times.allDay ? 'free' : 'busy'),
  });
  if (recur) event.addPropertyWithValue('rrule', recur);
  return serialize(calendar);
}

// ---- Finding what to change ----

/** One VEVENT in a resource plus what it is. */
interface Target {
  calendar: IcalComponent;
  /** The component to change: the series (master), an override, or a one-off event. */
  component: IcalComponent;
  master: IcalComponent | null;
  /** For one occurrence: its original start (RECURRENCE-ID). */
  recurrenceTime: IcalTime | null;
  /** True when `component` is an override that `locate` just made from the master. */
  created: boolean;
}

const isOverride = (c: IcalComponent) => c.hasProperty('recurrence-id');

function parse(ics: string): IcalComponent {
  const calendar = parseCalendarObject(ics);
  if (!calendar || calendar.getAllSubcomponents('vevent').length === 0) {
    throw new CalendarEditError(
      'The event in iCloud is not valid iCalendar, so it can’t be changed',
    );
  }
  return calendar;
}

const tzidOf = (component: IcalComponent, name: string): string | null => {
  const tzid = component.getFirstProperty(name)?.getParameter('tzid');
  return typeof tzid === 'string' && tzid !== '' ? tzid : null;
};

function zoneOfComponent(component: IcalComponent): string | null {
  return declaredZone(new ICAL.Event(component, { exceptions: [] }));
}

/** A copy of the master as an override for the occurrence at `time`. */
function overrideFor(master: IcalComponent, time: IcalTime): IcalComponent {
  const copy = new ICAL.Component(ICAL.parse(master.toString()) as unknown[]);
  for (const name of ['rrule', 'rdate', 'exdate', 'recurrence-id', 'duration', 'dtend']) {
    copy.removeAllProperties(name);
  }
  const tzid = tzidOf(master, 'dtstart');
  const occurrence = occurrenceAt(new ICAL.Event(master, { exceptions: [] }), time);
  setTime(copy, 'recurrence-id', time.clone(), tzid);
  setTime(copy, 'dtstart', occurrence.start.clone(), tzid);
  setTime(copy, 'dtend', occurrence.end.clone(), tzidOf(master, 'dtend') ?? tzid);
  return copy;
}

/**
 * Find the series or the one occurrence (by the `recurrenceId` the read tools return) to change.
 * With `createOverride`, an occurrence that isn't overridden yet gets an override copied from
 * the master, added to the calendar.
 */
function locate(
  calendar: IcalComponent,
  recurrenceId: string | undefined,
  floatingZone: string,
  createOverride: boolean,
): Target {
  const events = calendar.getAllSubcomponents('vevent');
  const master = events.find((c) => !isOverride(c)) ?? null;
  if (recurrenceId === undefined) {
    const component = master ?? events[0];
    if (!component) throw new CalendarEditError('The event has no VEVENT');
    return { calendar, component, master, recurrenceTime: null, created: false };
  }

  const fallback = master ? zoneOfComponent(master) : null;
  for (const override of events.filter(isOverride)) {
    const time = override.getFirstPropertyValue('recurrence-id');
    if (!(time instanceof ICAL.Time)) continue;
    const zone = fallback ?? zoneOfComponent(override);
    if (formatRecurrenceId(time, zone, floatingZone) === recurrenceId) {
      return { calendar, component: override, master, recurrenceTime: time, created: false };
    }
  }

  if (master?.hasProperty('rrule') || master?.hasProperty('rdate')) {
    const series = new ICAL.Event(master, { exceptions: [] });
    const iterator = series.iterator();
    for (let step = 0; step < MAX_RECURRENCE_STEPS; step++) {
      const next = iterator.next();
      if (!next) break;
      const formatted = formatRecurrenceId(next, fallback, floatingZone);
      if (formatted === recurrenceId) {
        if (!createOverride) {
          return { calendar, component: master, master, recurrenceTime: next, created: false };
        }
        const override = calendar.addSubcomponent(overrideFor(master, next));
        return { calendar, component: override, master, recurrenceTime: next, created: true };
      }
      if (formatted > recurrenceId) break;
    }
  }
  throw new CalendarEditError(
    `The event has no occurrence ${recurrenceId}. Use the recurrenceId from calendar_list_events.`,
  );
}

// ---- Updating ----

const wallSeconds = (t: IcalTime) =>
  Date.UTC(t.year, t.month - 1, t.day, t.hour, t.minute, t.second) / 1000;

/** Move a series' cancelled and changed occurrences along with a new series start. */
function shiftExceptions(calendar: IcalComponent, master: IcalComponent, seconds: number) {
  if (seconds === 0) return;
  const shift = (t: IcalTime) => {
    const moved = t.clone();
    moved.addDuration(ICAL.Duration.fromSeconds(seconds));
    return moved;
  };
  for (const name of ['exdate', 'rdate']) {
    for (const property of master.getAllProperties(name)) {
      const values = property.getValues().filter((v): v is IcalTime => v instanceof ICAL.Time);
      if (values.length === 0) continue;
      const tzid = property.getParameter('tzid');
      master.removeProperty(property);
      for (const value of values) {
        const moved = new ICAL.Property(name, master);
        if (typeof tzid === 'string' && !value.isDate) moved.setParameter('tzid', tzid);
        moved.setValue(shift(value));
        master.addProperty(moved);
      }
    }
  }
  for (const override of calendar.getAllSubcomponents('vevent').filter(isOverride)) {
    const original = override.getFirstPropertyValue('recurrence-id');
    if (!(original instanceof ICAL.Time)) continue;
    const start = override.getFirstPropertyValue('dtstart');
    // An occurrence that wasn't moved stays in step with the series.
    if (start instanceof ICAL.Time && wallSeconds(start) === wallSeconds(original)) {
      for (const name of ['dtstart', 'dtend']) {
        const value = override.getFirstPropertyValue(name);
        if (value instanceof ICAL.Time)
          setTime(override, name, shift(value), tzidOf(override, name));
      }
    }
    setTime(override, 'recurrence-id', shift(original), tzidOf(override, 'recurrence-id'));
  }
}

export interface UpdateOptions {
  recurrenceId: string | undefined;
  /** Zone floating recurrence ids are read in, as the read tools did when listing. */
  floatingZone: string;
  /**
   * Zone (IANA) for times when neither the caller nor the event names one. A floating event's
   * current wall-clock times are read in it too, so the times the caller doesn't change keep
   * their wall clock.
   */
  defaultZone: string;
  /** The event (or occurrence) as it is now, from `findEvent`. */
  current: EventDetail;
  now: Date;
}

/** An occurrence changed on its own earlier that keeps its own value for some fields. */
export interface KeptOccurrence {
  recurrenceId: string;
  keeps: string[];
}

export interface UpdatedEvent {
  ics: string;
  /** For a series change: occurrences that keep their own title, location and so on. */
  keptOccurrences: KeptOccurrence[];
}

/** The resource with the caller's changes applied to the series or one occurrence. */
export function updatedEventIcs(
  ics: string,
  fields: EventFields,
  options: UpdateOptions,
): UpdatedEvent {
  const calendar = parse(ics);
  const target = locate(calendar, options.recurrenceId, options.floatingZone, true);
  const { component, master } = target;
  const isSeries = target.recurrenceTime === null && component === master;
  const recurring = isSeries && (component.hasProperty('rrule') || component.hasProperty('rdate'));

  if (fields.recurrenceRule !== undefined && target.recurrenceTime !== null) {
    throw new CalendarEditError(
      'recurrenceRule can only be changed on the whole series: leave out recurrenceId',
    );
  }

  const timesChange =
    fields.start !== undefined ||
    fields.end !== undefined ||
    fields.allDay !== undefined ||
    fields.timeZone !== undefined;
  if (timesChange) {
    const current = options.current;
    // A zone named only by its own VTIMEZONE (e.g. "Tokyo Standard Time") reads as a wall clock
    // with no zone, so a kept start or end would be re-read in the default zone and move.
    const ownTzid = tzidOf(component, 'dtstart');
    if (
      !current.allDay &&
      current.timeZone === null &&
      ownTzid !== null &&
      (fields.start === undefined || fields.end === undefined)
    ) {
      throw new CalendarEditError(
        `This event’s time zone (${ownTzid}) isn’t one this server can convert, so change its ` +
          'times by giving both start and end.',
      );
    }
    // Read and write the times the caller keeps in the same zone, so they don't move.
    const currentZone = current.timeZone ?? options.defaultZone;
    const times = resolveTimes(
      fields,
      {
        times: currentTimes(current, currentZone),
        zone: current.allDay ? null : currentZone,
      },
      options.defaultZone,
    );
    const oldStart = component.getFirstPropertyValue('dtstart');
    const hasExceptions =
      recurring &&
      (component.hasProperty('exdate') ||
        calendar.getAllSubcomponents('vevent').some((c) => isOverride(c)));
    // A floating series becomes zoned when retimed, which its floating exceptions can't follow.
    const sameKind =
      times.allDay === current.allDay && (times.allDay || current.timeZone === times.zone);
    if (hasExceptions && !sameKind) {
      throw new CalendarEditError(
        'This series has changed or cancelled occurrences, so its time zone or all-day setting ' +
          'can’t be changed. Change single occurrences with recurrenceId instead.',
      );
    }
    writeTimes(calendar, component, times, recurring || fields.recurrenceRule != null);
    const newStart = component.getFirstPropertyValue('dtstart');
    if (hasExceptions && oldStart instanceof ICAL.Time && newStart instanceof ICAL.Time) {
      shiftExceptions(calendar, component, wallSeconds(newStart) - wallSeconds(oldStart));
    }
  }

  const before = isSeries ? copyOf(component) : null;
  applyFields(component, fields);
  const keptOccurrences =
    before === null ? [] : applyToOverrides(calendar, before, fields, options.floatingZone);

  if (fields.recurrenceRule !== undefined) {
    component.removeAllProperties('rrule');
    if (fields.recurrenceRule === null) {
      // No longer repeating: drop the exceptions with the rule.
      for (const name of ['rdate', 'exdate']) component.removeAllProperties(name);
      for (const override of calendar.getAllSubcomponents('vevent').filter(isOverride)) {
        calendar.removeSubcomponent(override);
      }
    } else {
      component.addPropertyWithValue('rrule', parseRecurrenceRule(fields.recurrenceRule));
    }
  }

  const start = component.getFirstPropertyValue('dtstart');
  if (start instanceof ICAL.Time) {
    // Timed to all-day: UNTIL is read in the old zone. All-day to timed: written in the new one.
    const tzid = tzidOf(component, 'dtstart');
    const zone = start.isDate
      ? (options.current.timeZone ?? options.defaultZone)
      : start.zone?.tzid === 'UTC'
        ? 'UTC'
        : tzid !== null && isValidTimeZone(tzid)
          ? tzid
          : options.defaultZone;
    matchUntil(component, start, zone);
  }

  stamp(component, options.now, true);
  return { ics: serialize(calendar), keptOccurrences };
}

const copyOf = (component: IcalComponent) =>
  new ICAL.Component(ICAL.parse(component.toString()) as unknown[]);

/** The series fields a caller can change, with how to compare them between components. */
const SERIES_FIELDS: {
  field: keyof EventFields;
  name: string;
  value: (c: IcalComponent) => string;
}[] = [
  { field: 'title', name: 'title', value: (c) => textOf(c, 'summary') },
  { field: 'location', name: 'location', value: (c) => textOf(c, 'location') },
  { field: 'description', name: 'description', value: (c) => textOf(c, 'description') },
  {
    field: 'availability',
    name: 'availability',
    value: (c) => textOf(c, 'transp').toUpperCase() || 'OPAQUE',
  },
  {
    field: 'alarmMinutesBefore',
    name: 'alarms',
    value: (c) =>
      c
        .getAllSubcomponents('valarm')
        .map((alarm) => String(alarm.getFirstPropertyValue('trigger') ?? ''))
        .sort()
        .join(','),
  },
];

function textOf(component: IcalComponent, name: string): string {
  return component
    .getAllProperties(name)
    .map((p) => String(p.getFirstValue() ?? ''))
    .join('\n');
}

/**
 * Carry a series change to the occurrences changed on their own earlier, field by field, where
 * they still had the series' old value. Where one had its own value it keeps it, as Calendar
 * does, and is returned so the preview can say so.
 */
function applyToOverrides(
  calendar: IcalComponent,
  before: IcalComponent,
  fields: EventFields,
  floatingZone: string,
): KeptOccurrence[] {
  const changing = SERIES_FIELDS.filter((f) => fields[f.field] !== undefined);
  if (changing.length === 0) return [];
  const fallback = zoneOfComponent(before);
  const kept: KeptOccurrence[] = [];
  for (const override of calendar.getAllSubcomponents('vevent').filter(isOverride)) {
    const follow: EventFields = {};
    const keeps: string[] = [];
    for (const f of changing) {
      if (f.value(override) === f.value(before))
        Object.assign(follow, { [f.field]: fields[f.field] });
      else keeps.push(f.name);
    }
    if (Object.keys(follow).length > 0) {
      applyFields(override, follow);
      const sequence = Number(override.getFirstPropertyValue('sequence') ?? 0);
      override.updatePropertyWithValue('sequence', Number.isFinite(sequence) ? sequence + 1 : 1);
    }
    const time = override.getFirstPropertyValue('recurrence-id');
    if (keeps.length > 0 && time instanceof ICAL.Time) {
      kept.push({ recurrenceId: formatRecurrenceId(time, fallback, floatingZone), keeps });
    }
  }
  return kept.sort((a, b) => a.recurrenceId.localeCompare(b.recurrenceId));
}

/**
 * RFC 5545: an RRULE's UNTIL has DTSTART's value type, and is in UTC when DTSTART has a zone.
 * After switching a series between all-day and timed (or a new rule written for the other
 * kind), convert UNTIL so it still ends the series on the same day.
 */
function matchUntil(component: IcalComponent, start: IcalTime, zone: string) {
  for (const property of component.getAllProperties('rrule')) {
    const recur = property.getFirstValue();
    if (!(recur instanceof ICAL.Recur) || !recur.until) continue;
    const until = recur.until;
    if (until.isDate === start.isDate) continue;
    const next = recur.clone();
    if (start.isDate) {
      // Timed to all-day: the date the last occurrence fell on, in the series' old zone.
      const isUtc = until.zone?.tzid === 'UTC' || until.zone?.tzid === 'Z';
      const epoch = isUtc
        ? until.toUnixTime() * 1000
        : zonedWallClockToEpoch(
            {
              year: until.year,
              month: until.month,
              day: until.day,
              hour: until.hour,
              minute: until.minute,
              second: until.second,
            },
            zone,
          );
      const w = wallClockAt(epoch, zone);
      next.until = ICAL.Time.fromData({ year: w.year, month: w.month, day: w.day, isDate: true });
    } else {
      // All-day to timed: the end of the last day, in the new zone, as UTC.
      const startOfNextDay = zonedWallClockToEpoch(
        { year: until.year, month: until.month, day: until.day + 1, hour: 0, minute: 0, second: 0 },
        zone,
      );
      next.until = ICAL.Time.fromJSDate(new Date(startOfNextDay - 1000), true);
    }
    property.setValue(next);
  }
}

// ---- Deleting one occurrence ----

/**
 * The resource without one occurrence: an EXDATE on the series (and its override removed), or
 * the lone override removed. `null` when nothing would be left, so the whole resource goes.
 */
export function withoutOccurrence(
  ics: string,
  recurrenceId: string,
  floatingZone: string,
  now: Date,
): string | null {
  const calendar = parse(ics);
  const target = locate(calendar, recurrenceId, floatingZone, false);
  const { master, recurrenceTime } = target;
  if (recurrenceTime === null) throw new CalendarEditError('Not an occurrence');

  if (target.component !== master) calendar.removeSubcomponent(target.component);
  if (master && (master.hasProperty('rrule') || master.hasProperty('rdate'))) {
    const exdate = new ICAL.Property('exdate', master);
    const tzid = tzidOf(master, 'dtstart');
    if (tzid !== null && !recurrenceTime.isDate) exdate.setParameter('tzid', tzid);
    exdate.setValue(recurrenceTime.clone());
    master.addProperty(exdate);
    stamp(master, now, true);
  }
  return calendar.getAllSubcomponents('vevent').length === 0 ? null : serialize(calendar);
}

// ---- Replying to an invitation ----

export type Reply = 'accepted' | 'tentative' | 'declined';

/** The account owner's ATTENDEE entries in a component. */
function myAttendees(component: IcalComponent, me: ReadonlySet<string>) {
  return component.getAllProperties('attendee').filter((attendee) => {
    const value = attendee.getFirstValue();
    return (
      typeof value === 'string' &&
      me.has(
        value
          .replace(/^mailto:/i, '')
          .trim()
          .toLowerCase(),
      )
    );
  });
}

/**
 * The resource with the owner's PARTSTAT set to `reply`, on one occurrence (an override is made
 * if needed) or on the series and every override they're invited to.
 */
export function repliedIcs(
  ics: string,
  reply: Reply,
  options: { recurrenceId: string | undefined; floatingZone: string; me: ReadonlySet<string> },
): string {
  const calendar = parse(ics);
  const target = locate(calendar, options.recurrenceId, options.floatingZone, true);
  const components =
    options.recurrenceId === undefined
      ? calendar.getAllSubcomponents('vevent')
      : [target.component];
  let found = 0;
  for (const component of components) {
    for (const attendee of myAttendees(component, options.me)) {
      attendee.setParameter('partstat', reply.toUpperCase());
      attendee.removeParameter('rsvp');
      found++;
    }
  }
  if (found === 0) {
    throw new CalendarEditError(
      'You are not on this invitation’s attendee list under any of your addresses. If you were ' +
        'invited under another address, pass it in myEmails.',
    );
  }
  return serialize(calendar);
}
