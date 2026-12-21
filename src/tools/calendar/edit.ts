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
import {
  isValidTimeZone,
  parseInstant,
  wallClockAt,
  zonedWallClockToEpoch,
  type WallClock,
} from './time.js';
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

const isUtc = (time: IcalTime) => time.zone?.tzid === 'UTC' || time.zone?.tzid === 'Z';

/**
 * Replace a date or date-time property, with TZID when the time is in a named zone. A UTC time
 * never gets one: `TZID=...:...Z` is invalid.
 */
function setTime(component: IcalComponent, name: string, time: IcalTime, tzid: string | null) {
  component.removeAllProperties(name);
  addTime(component, name, time, tzid);
}

/** Add one more date or date-time property, as `setTime` writes it. */
function addTime(component: IcalComponent, name: string, time: IcalTime, tzid: string | null) {
  const property = new ICAL.Property(name, component);
  if (tzid !== null && !time.isDate && !isUtc(time)) property.setParameter('tzid', tzid);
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
function stamp(component: IcalComponent, now: Date) {
  const utc = ICAL.Time.fromJSDate(now, true);
  component.updatePropertyWithValue('dtstamp', utc);
  component.updatePropertyWithValue('last-modified', utc.clone());
  bumpSequence(component);
}

function bumpSequence(component: IcalComponent) {
  const sequence = Number(component.getFirstPropertyValue('sequence') ?? 0);
  component.updatePropertyWithValue('sequence', Number.isFinite(sequence) ? sequence + 1 : 1);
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
  const start = event.getFirstPropertyValue('dtstart');
  if (start instanceof ICAL.Time) {
    matchUntil(event, start, times.allDay ? options.defaultZone : times.zone);
  }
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

/** How a series writes its times: DTSTART's value type, zone and TZID. */
interface SeriesClock {
  isDate: boolean;
  tzid: string | null;
  zone: IcalTime['zone'];
}

function clockOf(series: IcalComponent): SeriesClock | null {
  const start = series.getFirstPropertyValue('dtstart');
  if (!(start instanceof ICAL.Time)) return null;
  return { isDate: start.isDate, tzid: tzidOf(series, 'dtstart'), zone: start.zone };
}

/**
 * `time` (written with `tzid`) as the series writes its own times. Clients may store a
 * RECURRENCE-ID, EXDATE or RDATE in UTC or another zone. Left as is when it can't be converted.
 */
function onSeriesClock(time: IcalTime, tzid: string | null, clock: SeriesClock | null): IcalTime {
  if (clock === null || time.isDate) return time.clone();
  if (clock.isDate) return dateValue(time);
  const seriesUtc = clock.zone?.tzid === 'UTC' || clock.zone?.tzid === 'Z';
  if (isUtc(time) ? seriesUtc : tzid === clock.tzid) return time.clone();

  let epoch: number;
  if (isUtc(time) || time.zone?.component) epoch = time.toUnixTime() * 1000;
  else if (tzid !== null && isValidTimeZone(tzid)) epoch = zonedWallClockToEpoch(time, tzid);
  else return time.clone();
  if (seriesUtc) return dateTime(epoch, 'UTC');
  if (clock.tzid === null) return time.clone();
  if (isValidTimeZone(clock.tzid)) return dateTime(epoch, clock.tzid);
  return clock.zone?.component ? dateTime(epoch, 'UTC').convertToZone(clock.zone) : time.clone();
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
  // ical.js works the end out in DTSTART's zone, whatever zone the series' DTEND is in.
  setTime(copy, 'dtend', occurrence.end.clone(), tzid);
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

/** How a change of a series' times moves its other dates. */
interface SeriesShift {
  /** How the series wrote its times before the change. */
  clock: SeriesClock | null;
  /** How far the occurrences move, on the wall clock. */
  seconds: number;
  /** Length of an occurrence before and after, in seconds. */
  length: { from: number; to: number };
}

/** An event's length in seconds. */
const lengthOf = (event: IcalComponent) =>
  new ICAL.Event(event, { exceptions: [] }).duration.toSeconds();

function plusSeconds(time: IcalTime, seconds: number): IcalTime {
  const moved = time.clone();
  moved.addDuration(ICAL.Duration.fromSeconds(seconds));
  return moved;
}

/** Move a series' cancelled (EXDATE) and extra (RDATE) dates along with it. */
function shiftDates(master: IcalComponent, { clock, seconds }: SeriesShift) {
  if (seconds === 0) return;
  for (const name of ['exdate', 'rdate']) {
    for (const property of master.getAllProperties(name)) {
      const values = property.getValues().filter((v): v is IcalTime => v instanceof ICAL.Time);
      if (values.length === 0) continue;
      const param = property.getParameter('tzid');
      const tzid = typeof param === 'string' ? param : null;
      master.removeProperty(property);
      for (const value of values) {
        const time = plusSeconds(onSeriesClock(value, tzid, clock), seconds);
        addTime(master, name, time, clock?.tzid ?? tzid);
      }
    }
  }
}

/**
 * Carry a series' new times to the occurrences changed on their own earlier. One still at its
 * original time moves with the series, and one still as long as the series was gets the new
 * length. Returns what the others keep, so the preview can say so.
 */
function shiftOverrides(
  calendar: IcalComponent,
  shift: SeriesShift,
  floatingZone: string,
): KeptOccurrence[] {
  const { clock, seconds, length } = shift;
  const kept: KeptOccurrence[] = [];
  if (seconds === 0 && length.from === length.to) return kept;
  for (const override of calendar.getAllSubcomponents('vevent').filter(isOverride)) {
    const original = override.getFirstPropertyValue('recurrence-id');
    const start = override.getFirstPropertyValue('dtstart');
    if (!(original instanceof ICAL.Time) || !(start instanceof ICAL.Time)) continue;
    const keeps: string[] = [];
    const slot = onSeriesClock(original, tzidOf(override, 'recurrence-id'), clock);
    const startTzid = tzidOf(override, 'dtstart');
    const ownStart = onSeriesClock(start, startTzid, clock);
    const sameKind = start.isDate === slot.isDate;
    const onSlot = sameKind && wallSeconds(ownStart) === wallSeconds(slot);
    const ownLength = lengthOf(override);
    const sameLength = sameKind && ownLength === length.from;

    if (seconds !== 0 && !onSlot) keeps.push('start');
    if (length.from !== length.to && !sameLength) keeps.push('length');
    const moves = seconds !== 0 && onSlot;
    const resizes = length.from !== length.to && sameLength;
    if (moves || resizes) {
      const newStart = moves ? plusSeconds(ownStart, seconds) : start.clone();
      const tzid = moves ? (clock?.tzid ?? startTzid) : startTzid;
      override.removeAllProperties('duration');
      setTime(override, 'dtstart', newStart, tzid);
      const newLength = resizes ? length.to : ownLength;
      setTime(override, 'dtend', plusSeconds(newStart, newLength), tzid);
      bumpSequence(override);
    }
    const newSlot = plusSeconds(slot, seconds);
    if (seconds !== 0) {
      setTime(override, 'recurrence-id', newSlot, clock?.tzid ?? tzidOf(override, 'recurrence-id'));
    }
    if (keeps.length > 0) {
      kept.push({
        recurrenceId: formatRecurrenceId(newSlot, clock?.tzid ?? null, floatingZone),
        keeps,
      });
    }
  }
  return kept;
}

// ---- Moving a repeat rule ----

const WEEKDAYS = ['SU', 'MO', 'TU', 'WE', 'TH', 'FR', 'SA'];
const DAY_SECONDS = 24 * 60 * 60;

const secondsOfDay = (t: IcalTime) => (t.isDate ? 0 : t.hour * 3600 + t.minute * 60 + t.second);

const partsOf = (recur: IcalRecur, name: string) => recur.getComponent(name).map(String);

/** The rule without its end, to tell whether two rules fall on the same days. */
function patternOf(recur: IcalRecur): string {
  const pattern = recur.clone();
  pattern.until = null;
  pattern.count = null;
  return pattern.toString().split(';').sort().join(';');
}

/** True when the rule itself names its days, rather than taking them from DTSTART. */
const namesDays = (recur: IcalRecur) =>
  partsOf(recur, 'BYDAY').length > 0 || partsOf(recur, 'BYMONTHDAY').length > 0;

/**
 * The rule for a series whose first occurrence moves from `from` to `to`, so that every
 * occurrence moves with it: a Monday rule moved to a Tuesday start becomes a Tuesday rule. Where
 * the new days can't be told from the dates alone, asks for the rule instead of guessing.
 */
function movedPattern(recur: IcalRecur, from: IcalTime, to: IcalTime, days: number): IcalRecur {
  const next = recur.clone();
  const ask = new CalendarEditError(
    `This series repeats on ${recur.toString()}, and it isn’t clear which days it should repeat ` +
      'on after that move. Pass recurrenceRule too: the same rule to keep its days, or a new one.',
  );
  const fixesTime = ['BYHOUR', 'BYMINUTE', 'BYSECOND'].some((n) => partsOf(recur, n).length > 0);
  if (fixesTime && (from.isDate !== to.isDate || secondsOfDay(from) !== secondsOfDay(to))) {
    throw ask;
  }
  if (days === 0) return next;

  const byDay = partsOf(recur, 'BYDAY');
  const byMonthDay = partsOf(recur, 'BYMONTHDAY');
  const byMonth = partsOf(recur, 'BYMONTH');
  if (['BYSETPOS', 'BYYEARDAY', 'BYWEEKNO'].some((n) => partsOf(recur, n).length > 0)) throw ask;

  if (recur.freq === 'WEEKLY' || recur.freq === 'DAILY') {
    if (byMonthDay.length > 0 || byMonth.length > 0) throw ask;
    const turn = ((days % 7) + 7) % 7;
    if (byDay.length === 0 || turn === 0) return next;
    const moved = byDay.map((day) => {
      const index = WEEKDAYS.indexOf(day);
      if (index < 0) throw ask;
      return WEEKDAYS[(index + turn) % 7] ?? day;
    });
    if (moved.every((day) => byDay.includes(day))) return next;
    // Monday, Wednesday and Friday, now starting on a Wednesday: a move, or just a later start?
    const newDay = WEEKDAYS[to.dayOfWeek() - 1] ?? '';
    if (byDay.includes(newDay)) throw ask;
    next.setComponent('BYDAY', moved);
    // With INTERVAL, which days share a week matters, so the week turns with them.
    if (recur.interval > 1 && byDay.length > 1) {
      next.wkst = ((recur.wkst - 1 + turn) % 7) + 1;
    }
    return next;
  }

  if (byDay.length > 0) throw ask;
  if (byMonthDay.length > 0) {
    if (byMonthDay.length > 1 || byMonthDay[0] !== String(from.day)) throw ask;
    next.setComponent('BYMONTHDAY', [to.day]);
  }
  if (byMonth.length > 0 && from.month !== to.month) {
    if (recur.freq !== 'YEARLY' || byMonth.length > 1 || byMonth[0] !== String(from.month)) {
      throw ask;
    }
    next.setComponent('BYMONTH', [to.month]);
  }
  return next;
}

/**
 * UNTIL for a moved series, so it ends on the same occurrence as before. It is read on the old
 * wall clock and moves by whole days, and to a later time of day only when the last occurrence
 * would otherwise fall after it.
 */
function movedUntil(
  until: IcalTime,
  from: IcalTime,
  to: IcalTime,
  days: number,
  clock: SeriesClock | null,
  oldZone: string,
  newZone: string | null,
): IcalTime {
  const old = until.isDate
    ? until
    : clock && clock.tzid !== null
      ? onSeriesClock(until, null, clock)
      : isUtc(until) && clock?.zone?.tzid !== 'UTC'
        ? dateTime(until.toUnixTime() * 1000, oldZone)
        : until;
  const endOfDay = DAY_SECONDS - 1;
  let time = old.isDate ? endOfDay : secondsOfDay(old);
  let shift = days;
  if (time >= secondsOfDay(from)) time = Math.max(time, secondsOfDay(to));
  else if (to.isDate || time >= secondsOfDay(to)) {
    // The old last day had no occurrence, and at the new time it would.
    shift -= 1;
    time = endOfDay;
  }
  const day = addDays(old, shift);
  if (to.isDate || newZone === null) return dateValue(day);
  const wall: WallClock = {
    ...day,
    hour: Math.floor(time / 3600),
    minute: Math.floor(time / 60) % 60,
    second: time % 60,
  };
  return dateTime(zonedWallClockToEpoch(wall, newZone), 'UTC');
}

/**
 * Whether adding the same number of days to each date matches how a monthly or yearly rule
 * moves. Months differ in length and weekdays fall differently, so only a move between days
 * 1 to 28 of one month does.
 */
function movesEvenly(recur: IcalRecur, from: IcalTime, to: IcalTime): boolean {
  if (recur.freq === 'DAILY' || recur.freq === 'WEEKLY') return true;
  return (
    partsOf(recur, 'BYDAY').length === 0 &&
    from.year === to.year &&
    from.month === to.month &&
    from.day <= 28 &&
    to.day <= 28
  );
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
  let keptTimes: KeptOccurrence[] = [];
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
    const clock = clockOf(component);
    const oldLength = lengthOf(component);
    // Clearing the rule drops all of these, so nothing has to follow.
    const hasExceptions =
      recurring &&
      fields.recurrenceRule !== null &&
      (component.hasProperty('exdate') ||
        component.hasProperty('rdate') ||
        calendar.getAllSubcomponents('vevent').some((c) => isOverride(c)));
    // A floating series becomes zoned when retimed, which its floating exceptions can't follow.
    const sameKind =
      times.allDay === current.allDay && (times.allDay || current.timeZone === times.zone);
    if (hasExceptions && !sameKind) {
      throw new CalendarEditError(
        'This series has changed, cancelled or extra occurrences, so its time zone or all-day setting ' +
          'can’t be changed. Change single occurrences with recurrenceId instead.',
      );
    }
    writeTimes(calendar, component, times, recurring || fields.recurrenceRule != null);
    const newStart = component.getFirstPropertyValue('dtstart');
    if (
      recurring &&
      fields.recurrenceRule !== null &&
      oldStart instanceof ICAL.Time &&
      newStart instanceof ICAL.Time
    ) {
      const days = dayNumber(newStart) - dayNumber(oldStart);
      const rules = component.getAllProperties('rrule').flatMap((property) => {
        const recur = property.getFirstValue();
        return recur instanceof ICAL.Recur ? [{ property, recur }] : [];
      });
      const given =
        fields.recurrenceRule === undefined ? null : parseRecurrenceRule(fields.recurrenceRule);
      if (given === null) {
        for (const { property, recur } of rules) {
          const next = movedPattern(recur, oldStart, newStart, days);
          if (recur.until) {
            const zone = times.allDay ? null : times.zone;
            next.until = movedUntil(
              recur.until,
              oldStart,
              newStart,
              days,
              clock,
              currentZone,
              zone,
            );
          }
          if (next.toString() !== recur.toString()) property.setValue(next);
        }
      }
      if (hasExceptions) {
        // The caller kept a rule that names its days: only the time of day moves.
        const keepsDays =
          given !== null &&
          namesDays(given) &&
          rules.some(({ recur }) => patternOf(recur) === patternOf(given));
        if (
          days !== 0 &&
          !keepsDays &&
          !rules.every(
            ({ recur }) =>
              movesEvenly(recur, oldStart, newStart) &&
              movesEvenly(given ?? recur, oldStart, newStart),
          )
        ) {
          throw new CalendarEditError(
            'This series has changed, cancelled or extra occurrences that can’t be matched to ' +
              'its new days, so it can’t be moved to that date. Change its time only, or change ' +
              'single occurrences with recurrenceId instead.',
          );
        }
        const shift: SeriesShift = {
          clock,
          seconds: keepsDays
            ? secondsOfDay(newStart) - secondsOfDay(oldStart)
            : wallSeconds(newStart) - wallSeconds(oldStart),
          length: { from: oldLength, to: lengthOf(component) },
        };
        shiftDates(component, shift);
        keptTimes = shiftOverrides(calendar, shift, options.floatingZone);
      }
    }
  }

  const before = isSeries ? copyOf(component) : null;
  applyFields(component, fields);
  const keptOccurrences =
    before === null || fields.recurrenceRule === null
      ? []
      : mergeKept(keptTimes, applyToOverrides(calendar, before, fields, options.floatingZone));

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

  stamp(component, options.now);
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
      bumpSequence(override);
    }
    const time = override.getFirstPropertyValue('recurrence-id');
    if (keeps.length > 0 && time instanceof ICAL.Time) {
      kept.push({ recurrenceId: formatRecurrenceId(time, fallback, floatingZone), keeps });
    }
  }
  return kept;
}

/** One entry per occurrence, in date order. */
function mergeKept(...lists: KeptOccurrence[][]): KeptOccurrence[] {
  const merged = new Map<string, string[]>();
  for (const { recurrenceId, keeps } of lists.flat()) {
    merged.set(recurrenceId, [...(merged.get(recurrenceId) ?? []), ...keeps]);
  }
  return [...merged]
    .map(([recurrenceId, keeps]) => ({ recurrenceId, keeps }))
    .sort((a, b) => a.recurrenceId.localeCompare(b.recurrenceId));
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
      const epoch = isUtc(until)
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
    // An override may name its slot in UTC or another zone; EXDATE is written as DTSTART is.
    const slotTzid =
      target.component === master
        ? tzidOf(master, 'dtstart')
        : tzidOf(target.component, 'recurrence-id');
    const slot = onSeriesClock(recurrenceTime, slotTzid, clockOf(master));
    addTime(master, 'exdate', slot, tzidOf(master, 'dtstart'));
    stamp(master, now);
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
