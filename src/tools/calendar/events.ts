import { createHash } from 'node:crypto';
import ICAL from 'ical.js';
import { foldText } from '../../util/fold.js';
import { FeedError } from './feed.js';
import { limitRecurrenceSearch } from './recurrenceLimit.js';
import {
  formatDate,
  formatFloating,
  formatInstant,
  formatWithOffset,
  isValidTimeZone,
  zonedWallClockToEpoch,
  type WallClock,
} from './time.js';

limitRecurrenceSearch();

type IcalTime = InstanceType<typeof ICAL.Time>;
type IcalEvent = InstanceType<typeof ICAL.Event>;
type IcalComponent = InstanceType<typeof ICAL.Component>;

/** Hard cap on recurrence steps per event, so a broken RRULE can't spin forever. */
export const MAX_RECURRENCE_STEPS = 50_000;

/** Where an event lives, used to build ids and labels. */
export interface EventSource {
  /** `<calendarId>/<resource>.ics`, stable across calls. */
  id: string;
  calendarId: string;
  calendarName: string | null;
}

export interface FormatOptions {
  /**
   * IANA zone to show times in. When unset, timed events use their own zone, and floating times
   * are left without an offset.
   */
  displayTimeZone?: string;
  /** Zone that floating times and all-day dates are read in when filtering by range. */
  rangeTimeZone: string;
}

export interface EventTime {
  /** `YYYY-MM-DD` for all-day; otherwise ISO 8601 with offset (or none if floating). */
  start: string;
  /** Exclusive. For all-day events, the day after the last day. */
  end: string;
  allDay: boolean;
  /**
   * IANA zone of the event, or `null` for all-day and floating events, and for a zone with no IANA
   * name (Outlook's "Pacific Standard Time"), whose times still carry their offset.
   */
  timeZone: string | null;
}

export interface EventSummary extends EventTime {
  id: string;
  calendarId: string;
  calendarName: string | null;
  uid: string;
  /** Identifies one occurrence of a recurring event; pass it to `get_event`. */
  recurrenceId: string | null;
  recurring: boolean;
  title: string | null;
  location: string | null;
  status: string | null;
  /**
   * The account owner's reply to an invitation: `accepted`, `tentative` (maybe), `declined`,
   * `needs-action` (not answered yet), `delegated`, or `organizer` when they sent it. `null` when
   * the event has no attendees (not an invitation) or none of them could be matched to the owner.
   */
  myResponse: string | null;
}

/**
 * Who was invited to one occurrence, kept so `myResponse` can be worked out once the owner's
 * addresses are known. Emails are lower-cased, without `mailto:`.
 */
export interface Attendance {
  organizer: string | null;
  attendees: { email: string; status: string }[];
  /** For a subscribed feed, the address its owner is invited as, if it can be inferred. */
  feedOwner: string | null;
}

export interface Person {
  name: string | null;
  email: string | null;
}

export interface Attendee extends Person {
  role: string | null;
  status: string | null;
}

export interface EventDetail extends EventSummary {
  description: string | null;
  url: string | null;
  organizer: Person | null;
  attendees: Attendee[];
  /** The RRULE as written, e.g. `FREQ=WEEKLY;BYDAY=MO`, on the series (not on single occurrences). */
  recurrenceRule: string | null;
  /** `busy` or `free`. */
  availability: 'busy' | 'free';
  categories: string[];
  alarms: Alarm[];
  /** Files attached to the event. Read one with calendar_read_attachment and its `index`. */
  attachments: EventAttachment[];
  created: string | null;
  lastModified: string | null;
}

/** One ATTACH property of an event. */
export interface EventAttachment {
  /** 1-based position among the event's attachments. */
  index: number;
  filename: string | null;
  mimeType: string | null;
  /** Size in bytes, when the event says or the data is inline. */
  size: number | null;
  /**
   * `inline`: the file is stored in the event. `icloud`: a file uploaded to iCloud Calendar
   * (RFC 8607 managed attachment). `link`: a link to somewhere else, which is never downloaded.
   */
  source: 'inline' | 'icloud' | 'link';
  /** The address of a `link` attachment. Null for the others. */
  url: string | null;
}

/** An attachment with what it takes to read it. Internal: never returned as is. */
export interface AttachmentData extends EventAttachment {
  /** Base64 data of an inline attachment. */
  base64: string | null;
  /** Download URL of an iCloud attachment. */
  managedUrl: string | null;
}

/** One VALARM reminder on an event. */
export interface Alarm {
  /** `display`, `audio`, `email`, ... lower-cased, or `null` when the alarm doesn't say. */
  action: string | null;
  /**
   * For a relative trigger, minutes before `relativeTo` (negative means after it), e.g. `15` for
   * "15 minutes before the start". `null` for an absolute trigger.
   */
  minutesBefore: number | null;
  /** What a relative trigger counts from; `null` for an absolute trigger. */
  relativeTo: 'start' | 'end' | null;
  /** For an absolute trigger, the UTC instant it fires at (ISO 8601); otherwise `null`. */
  at: string | null;
}

/** `ICAL.Event#getOccurrenceDetails` result (its bundled typings don't resolve these types). */
interface OccurrenceDetails {
  recurrenceId: IcalTime;
  item: IcalEvent;
  startDate: IcalTime;
  endDate: IcalTime;
}

export function occurrenceAt(series: IcalEvent, time: IcalTime): Occurrence {
  const getDetails = series.getOccurrenceDetails.bind(series) as (t: IcalTime) => unknown;
  const details = getDetails(time) as OccurrenceDetails;
  return {
    event: details.item,
    start: details.startDate,
    end: details.endDate,
    recurrenceId: details.recurrenceId,
  };
}

/** Without a DTSTART, ical.js would start the series in the year 0. */
export function iteratorOf(series: IcalEvent) {
  if (!series.component.hasProperty('dtstart')) throw new Error('The series has no DTSTART');
  return series.iterator();
}

export interface Occurrence {
  event: IcalEvent;
  start: IcalTime;
  end: IcalTime;
  /** Original start of this occurrence, if it belongs to a series. */
  recurrenceId: IcalTime | null;
}

/** Parse one `.ics` resource. Returns `null` if it isn't valid iCalendar. */
export function parseCalendarObject(ics: string): IcalComponent | null {
  try {
    const component = new ICAL.Component(ICAL.parse(ics) as unknown[]);
    return component.name === 'vcalendar' ? component : null;
  } catch {
    return null;
  }
}

const VEVENT_BLOCK = /^BEGIN:VEVENT[ \t]*$[\s\S]*?^END:VEVENT[ \t]*$/gim;

/** SUMMARY of a VEVENT that can't be parsed, read straight from its text. */
function rawTitle(ics: string): string | null {
  const match = /^SUMMARY(?:;[^:\r\n]*)?:(.*)$/im.exec(ics.replace(/\r?\n[ \t]/g, ''));
  return match?.[1]?.replace(/\\([,;\\])/g, '$1').trim() || null;
}

/**
 * Parse a calendar for reading. ical.js rejects a whole file over one bad line (an unknown RRULE
 * part, say), so when it does, the VEVENTs it can't parse are left out and reported. Never write
 * the result back: that would delete them. Edits use `parseCalendarObject`.
 */
function readCalendar(
  ics: string,
  onUnreadable: (title: string | null) => void = () => undefined,
): IcalComponent | null {
  const whole = parseCalendarObject(ics);
  if (whole) return whole;
  const dropped: string[] = [];
  const readable = ics.replace(VEVENT_BLOCK, (block) => {
    try {
      ICAL.parse(block);
      return block;
    } catch {
      dropped.push(block);
      return '';
    }
  });
  const calendar = dropped.length > 0 ? parseCalendarObject(readable) : null;
  if (calendar) for (const block of dropped) onUnreadable(rawTitle(block));
  return calendar;
}

/** The TZID parameter of DTSTART, used when the resource has no VTIMEZONE for it. */
export function declaredZone(event: IcalEvent): string | null {
  const tzid = event.component.getFirstProperty('dtstart')?.getParameter('tzid');
  return typeof tzid === 'string' && tzid !== '' ? tzid : null;
}

/** IANA zone of a time, if it has one we can name. */
function zoneOf(time: IcalTime, fallback: string | null): string | null {
  if (time.isDate) return null;
  const tzid = time.zone?.tzid;
  if (tzid === 'UTC' || tzid === 'Z') return 'UTC';
  if (tzid && tzid !== 'floating' && isValidTimeZone(tzid)) return tzid;
  if (fallback && isValidTimeZone(fallback)) return fallback;
  return null;
}

function wallClock(time: IcalTime): WallClock {
  return {
    year: time.year,
    month: time.month,
    day: time.day,
    hour: time.hour,
    minute: time.minute,
    second: time.second,
  };
}

/** Whether the time's zone is defined by a VTIMEZONE in the resource, so ical.js knows its rules. */
function hasZoneRules(time: IcalTime): boolean {
  const component = time.zone?.component as IcalComponent | null | undefined;
  return (
    component?.getFirstSubcomponent('standard') != null ||
    component?.getFirstSubcomponent('daylight') != null
  );
}

/** Epoch milliseconds for a time; floating times and dates are read in `floatingZone`. */
function toEpoch(time: IcalTime, fallbackZone: string | null, floatingZone: string): number {
  const tzid = time.zone?.tzid;
  if (time.isDate) return zonedWallClockToEpoch(wallClock(time), floatingZone);
  if (tzid === 'UTC' || tzid === 'Z') return time.toUnixTime() * 1000;
  if (hasZoneRules(time)) return time.toUnixTime() * 1000;
  // TZID without a VTIMEZONE: fall back to the runtime's IANA data.
  const zone = zoneOf(time, fallbackZone);
  return zonedWallClockToEpoch(wallClock(time), zone ?? floatingZone);
}

function formatTime(
  time: IcalTime,
  fallbackZone: string | null,
  options: FormatOptions,
): { value: string; zone: string | null } {
  if (time.isDate) return { value: formatDate(time), zone: null };
  const zone = zoneOf(time, fallbackZone);
  if (zone === null && options.displayTimeZone === undefined) {
    if (hasZoneRules(time)) {
      // A real zone without an IANA name, as Outlook writes them: say which instant it is.
      const instant = toEpoch(time, fallbackZone, options.rangeTimeZone);
      return { value: formatWithOffset(wallClock(time), instant), zone: null };
    }
    return { value: formatFloating(wallClock(time)), zone: null };
  }
  const epoch = toEpoch(time, fallbackZone, options.rangeTimeZone);
  return { value: formatInstant(epoch, options.displayTimeZone ?? zone ?? 'UTC'), zone };
}

/** `recurrenceId` as shown to callers: a date for all-day series, else a UTC instant. */
export function formatRecurrenceId(
  time: IcalTime,
  fallbackZone: string | null,
  floating: string,
): string {
  if (time.isDate) return formatDate(time);
  return new Date(toEpoch(time, fallbackZone, floating)).toISOString().replace('.000Z', 'Z');
}

export function endOf(event: IcalEvent, start: IcalTime): IcalTime {
  if (event.component.hasProperty('dtend') || event.component.hasProperty('duration')) {
    return event.endDate;
  }
  // RFC 5545: no DTEND/DURATION means one day for a date, zero length for a date-time.
  const end = start.clone();
  if (start.isDate) end.day += 1;
  return end;
}

const titleOf = (component: IcalComponent): string | null => {
  const title = component.getFirstPropertyValue('summary');
  return typeof title === 'string' && title !== '' ? title : null;
};

/**
 * Every VEVENT in a resource, grouped into series (master plus its overrides) by UID. An override
 * whose RECURRENCE-ID can't be read is reported and left out.
 */
function seriesIn(
  calendar: IcalComponent,
  onUnreadable: (title: string | null) => void = () => undefined,
): IcalEvent[] {
  const vevents = calendar.getAllSubcomponents('vevent');
  const masters = new Map<string, IcalEvent>();
  const exceptions: IcalComponent[] = [];
  for (const vevent of vevents) {
    if (vevent.hasProperty('recurrence-id')) exceptions.push(vevent);
    else {
      // Pass `exceptions` so ical.js doesn't attach every override in the file regardless of UID.
      const master = new ICAL.Event(vevent, { exceptions: [] });
      masters.set(String(vevent.getFirstPropertyValue('uid') ?? ''), master);
    }
  }
  const orphans: IcalEvent[] = [];
  for (const exception of exceptions) {
    const master = masters.get(String(exception.getFirstPropertyValue('uid') ?? ''));
    // An invitation to a single occurrence arrives without its master: show it on its own.
    if (master) {
      try {
        master.relateException(exception);
      } catch {
        onUnreadable(titleOf(exception));
      }
    } else orphans.push(new ICAL.Event(exception));
  }
  return [...masters.values(), ...orphans];
}

/** Occurrences of a series that overlap `[rangeStart, rangeEnd)`. */
function* occurrences(
  event: IcalEvent,
  rangeStart: number,
  rangeEnd: number,
  floatingZone: string,
  onUnreadable: (title: string | null) => void,
): Generator<Occurrence> {
  const fallback = declaredZone(event);
  const overlaps = (start: IcalTime, end: IcalTime) => {
    const s = toEpoch(start, fallback, floatingZone);
    const e = toEpoch(end, fallback, floatingZone);
    // Zero-length events count if they start inside the range.
    return e > s ? s < rangeEnd && e > rangeStart : s >= rangeStart && s < rangeEnd;
  };

  if (!event.isRecurring()) {
    const start = event.startDate;
    const end = endOf(event, start);
    if (overlaps(start, end)) {
      const recurrenceId = event.isRecurrenceException() ? event.recurrenceId : null;
      yield { event, start, end, recurrenceId };
    }
    return;
  }

  // Overrides can move an occurrence later than its original slot, so look a little past the end.
  const iterator = iteratorOf(event);
  const lookahead = 366 * 24 * 60 * 60 * 1000;
  for (let step = 0; step < MAX_RECURRENCE_STEPS; step++) {
    const next = iterator.next();
    if (!next) return;
    if (toEpoch(next, fallback, floatingZone) >= rangeEnd + lookahead) return;
    let occurrence: Occurrence;
    let inRange: boolean;
    try {
      occurrence = occurrenceAt(event, next);
      inRange = overlaps(occurrence.start, occurrence.end);
    } catch (error) {
      // One changed occurrence with bad times shouldn't hide the rest of the series.
      const override = (event.exceptions as unknown as Record<string, IcalEvent>)[next.toString()];
      if (!override) throw error;
      onUnreadable(titleOf(override.component));
      continue;
    }
    if (inRange) yield occurrence;
  }
}

function summarise(
  occurrence: Occurrence,
  series: IcalEvent,
  source: EventSource,
  options: FormatOptions,
): EventSummary {
  const fallback = declaredZone(series);
  const start = formatTime(occurrence.start, fallback, options);
  const end = formatTime(occurrence.end, fallback, options);
  const component = occurrence.event.component;
  return {
    id: source.id,
    calendarId: source.calendarId,
    calendarName: source.calendarName,
    uid: occurrence.event.uid,
    recurrenceId: occurrence.recurrenceId
      ? formatRecurrenceId(occurrence.recurrenceId, fallback, options.rangeTimeZone)
      : null,
    recurring: series.isRecurring() || occurrence.recurrenceId !== null,
    title: occurrence.event.summary || null,
    start: start.value,
    end: end.value,
    allDay: occurrence.start.isDate,
    timeZone: start.zone,
    location: occurrence.event.location || null,
    status: eventStatus(component),
    myResponse: null,
  };
}

const emailOf = (value: unknown): string | null => {
  if (typeof value !== 'string') return null;
  const email = value
    .replace(/^mailto:/i, '')
    .trim()
    .toLowerCase();
  return email === '' ? null : email;
};

/** RFC 5545: an ATTENDEE without PARTSTAT hasn't answered. */
const partstatOf = (value: unknown) =>
  typeof value === 'string' && value.trim() !== '' ? value.trim().toLowerCase() : 'needs-action';

function attendanceOf(component: IcalComponent, feedOwner: string | null): Attendance {
  const attendees = component.getAllProperties('attendee').flatMap((attendee) => {
    const email = emailOf(attendee.getFirstValue());
    return email === null ? [] : [{ email, status: partstatOf(attendee.getParameter('partstat')) }];
  });
  return {
    organizer: emailOf(component.getFirstProperty('organizer')?.getFirstValue()),
    attendees,
    feedOwner,
  };
}

/**
 * The owner's reply, given every address that is theirs. Their attendee entry wins (Apple lists
 * the organizer as an accepted attendee too); otherwise `organizer` if they sent it. Events
 * without attendees aren't invitations, so they get `null`.
 */
export function myResponse(attendance: Attendance, me: ReadonlySet<string>): string | null {
  if (attendance.attendees.length === 0) return null;
  const isMe = (email: string | null) =>
    email !== null && (me.has(email) || email === attendance.feedOwner);
  const mine = attendance.attendees.find((a) => isMe(a.email));
  if (mine) return mine.status;
  return isMe(attendance.organizer) ? 'organizer' : null;
}

/**
 * Whose calendar a subscribed feed is, as the address they're invited as. A private feed of
 * one person's calendar (Google's "secret address" does this) puts that person on every
 * invitation, often as the only attendee, so the one address on every event that has attendees
 * is the owner. X-WR-CALNAME, which Google sets to the owner's address for a primary calendar,
 * settles it when it's an address: it must be on all of them too.
 *
 * Without that, the address could also be someone the owner invites every time. So it takes at
 * least two invitations that don't all come from one other organizer; otherwise nobody is
 * inferred, because a wrong guess would show a guest's "no" as the owner's and free the time.
 */
function inferFeedOwner(calendar: IcalComponent): string | null {
  const invited = calendar.getAllSubcomponents('vevent').flatMap((vevent) => {
    const { organizer, attendees } = attendanceOf(vevent, null);
    const uid = String(vevent.getFirstPropertyValue('uid') ?? '');
    return attendees.length > 0 ? [{ uid, organizer, emails: attendees.map((a) => a.email) }] : [];
  });
  const [first, ...rest] = invited;
  if (first === undefined) return null;
  const common = first.emails.filter((email) => rest.every((i) => i.emails.includes(email)));
  const unique = [...new Set(common)];

  const name = emailOf(calendar.getFirstPropertyValue('x-wr-calname'));
  if (name !== null && /^[^\s@]+@[^\s@]+$/.test(name)) return unique.includes(name) ? name : null;

  const [only] = unique;
  if (only === undefined || unique.length > 1) return null;
  if (new Set(invited.map((i) => i.uid)).size < 2) return null;
  const sameSender = rest.every((i) => i.organizer === first.organizer);
  return sameSender && first.organizer !== null && first.organizer !== only ? null : only;
}

/** The feed owner's address (see `inferFeedOwner`), for `calendar_get_event`. */
export function feedOwnerOf(ics: string): string | null {
  const calendar = readCalendar(ics);
  return calendar ? inferFeedOwner(calendar) : null;
}

/**
 * `tentative`, `confirmed` or `cancelled`. Apple Calendar only writes STATUS on invitations, so an
 * event without one is reported as `confirmed`, which is how Calendar shows it.
 */
function eventStatus(component: IcalComponent): string {
  const status = component.getFirstPropertyValue('status');
  return typeof status === 'string' && status.trim() !== ''
    ? status.trim().toLowerCase()
    : 'confirmed';
}

/**
 * The event's reminders. Apple stores a placeholder `ACTION:NONE` alarm (for "no alert" on a
 * default) that never fires, so it is left out.
 */
function alarmsOf(component: IcalComponent): Alarm[] {
  return component.getAllSubcomponents('valarm').flatMap((alarm): Alarm[] => {
    const rawAction = alarm.getFirstPropertyValue('action');
    const action = typeof rawAction === 'string' ? rawAction.trim().toLowerCase() || null : null;
    if (action === 'none') return [];
    const trigger = alarm.getFirstProperty('trigger');
    const value: unknown = trigger?.getFirstValue();
    if (value instanceof ICAL.Duration) {
      const related = trigger?.getParameter('related');
      const minutes = -value.toSeconds() / 60;
      return [
        {
          action,
          minutesBefore: Object.is(minutes, -0) ? 0 : minutes,
          relativeTo:
            typeof related === 'string' && related.toUpperCase() === 'END' ? 'end' : 'start',
          at: null,
        },
      ];
    }
    if (value instanceof ICAL.Time) {
      return [
        {
          action,
          minutesBefore: null,
          relativeTo: null,
          at: value.toJSDate().toISOString().replace('.000Z', 'Z'),
        },
      ];
    }
    return [{ action, minutesBefore: null, relativeTo: null, at: null }];
  });
}

/** An occurrence plus its instants, for sorting across calendars and finding free time. */
export interface ExpandedEvent {
  event: EventSummary;
  startEpoch: number;
  endEpoch: number;
  /** False for events marked free (TRANSP:TRANSPARENT) or cancelled. */
  busy: boolean;
  attendance: Attendance;
}

export interface ExpandOptions extends FormatOptions {
  /**
   * Keep only occurrences whose title, location, description, organizer, attendees or categories
   * contain this text (case-insensitive).
   */
  text?: string;
  /**
   * Called with the title (if known) of each event that is left out because it can't be read, e.g.
   * without a valid DTSTART. The other events are still returned.
   */
  onUnreadable?: (title: string | null) => void;
}

/** Lower-cased text the `text` filter searches in. */
function searchableText(event: IcalEvent): string {
  const component = event.component;
  const parts: unknown[] = [event.summary, event.location, event.description];
  const people = [
    ...component.getAllProperties('organizer'),
    ...component.getAllProperties('attendee'),
  ];
  for (const person of people) {
    parts.push(person.getParameter('cn'), person.getFirstValue());
  }
  for (const property of component.getAllProperties('categories')) {
    parts.push(...(property.getValues() as unknown[]));
  }
  return foldText(
    parts
      .filter((p): p is string => typeof p === 'string')
      .join('\n')
      .replace(/mailto:/gi, ''),
  );
}

function isBusy(event: IcalEvent): boolean {
  const component = event.component;
  const transp = component.getFirstPropertyValue('transp');
  const status = component.getFirstPropertyValue('status');
  return transp !== 'TRANSPARENT' && status !== 'CANCELLED';
}

/** Every occurrence in one resource that overlaps the range, as clean JSON. */
export function expandEvents(
  ics: string,
  source: EventSource,
  rangeStart: number,
  rangeEnd: number,
  options: ExpandOptions,
): ExpandedEvent[] {
  const calendar = readCalendar(ics, options.onUnreadable);
  if (!calendar) {
    options.onUnreadable?.(rawTitle(ics));
    return [];
  }
  const series = seriesIn(calendar, options.onUnreadable);
  return expandSeries(series, () => source, rangeStart, rangeEnd, options, null);
}

/** Where one event of a subscribed calendar's feed lives; `id` is derived from its UID. */
export interface FeedSource {
  calendarId: string;
  calendarName: string | null;
}

/**
 * The resource name a feed event gets in its id, `<hash of UID>.ics`. A feed is one big
 * VCALENDAR, so there is no per-event resource; hashing the UID gives a stable, path-safe name.
 */
export function feedResourceName(uid: string): string {
  return `${createHash('sha256').update(uid, 'utf8').digest('hex').slice(0, 32)}.ics`;
}

const uidOf = (series: IcalEvent) => String(series.component.getFirstPropertyValue('uid') ?? '');

const feedEventSource = (source: FeedSource, series: IcalEvent): EventSource => ({
  id: `${source.calendarId}/${feedResourceName(uidOf(series))}`,
  calendarId: source.calendarId,
  calendarName: source.calendarName,
});

/**
 * Every occurrence in a subscribed calendar's feed that overlaps the range. Throws a FeedError if
 * the feed as a whole can't be parsed.
 */
export function expandFeed(
  ics: string,
  source: FeedSource,
  rangeStart: number,
  rangeEnd: number,
  options: ExpandOptions,
): ExpandedEvent[] {
  const calendar = readCalendar(ics, options.onUnreadable);
  if (!calendar) throw new FeedError('The subscribed calendar’s feed is not readable iCalendar');
  return expandSeries(
    seriesIn(calendar, options.onUnreadable),
    (series) => feedEventSource(source, series),
    rangeStart,
    rangeEnd,
    options,
    inferFeedOwner(calendar),
  );
}

function expandSeries(
  all: IcalEvent[],
  sourceOf: (series: IcalEvent) => EventSource,
  rangeStart: number,
  rangeEnd: number,
  options: ExpandOptions,
  feedOwner: string | null,
): ExpandedEvent[] {
  const needle = options.text === undefined ? undefined : foldText(options.text);
  const results: ExpandedEvent[] = [];
  const onUnreadable = options.onUnreadable ?? (() => undefined);
  for (const series of all) {
    try {
      const fallback = declaredZone(series);
      const source = sourceOf(series);
      for (const occurrence of occurrences(
        series,
        rangeStart,
        rangeEnd,
        options.rangeTimeZone,
        onUnreadable,
      )) {
        if (needle !== undefined && !searchableText(occurrence.event).includes(needle)) continue;
        results.push({
          event: summarise(occurrence, series, source, options),
          startEpoch: toEpoch(occurrence.start, fallback, options.rangeTimeZone),
          endEpoch: toEpoch(occurrence.end, fallback, options.rangeTimeZone),
          busy: isBusy(occurrence.event),
          attendance: attendanceOf(occurrence.event.component, feedOwner),
        });
      }
    } catch {
      // ical.js throws on a missing or malformed DTSTART, DTEND, UNTIL, EXDATE and so on.
      onUnreadable(titleOf(series.component));
    }
  }
  return results;
}

const ICLOUD_HOST = /^([a-z0-9-]+\.)*icloud\.com$/i;

const stringParam = (property: InstanceType<typeof ICAL.Property>, name: string) => {
  const value = property.getParameter(name);
  return typeof value === 'string' && value !== '' ? value : null;
};

/** The ATTACH properties of an event, in order. */
export function attachmentsOf(component: IcalComponent): AttachmentData[] {
  return component.getAllProperties('attach').map((property, i) => {
    const value: unknown = property.getFirstValue();
    const filename =
      stringParam(property, 'filename') ??
      stringParam(property, 'x-apple-filename') ??
      stringParam(property, 'x-filename');
    const mimeType = stringParam(property, 'fmttype')?.toLowerCase() ?? null;
    const sizeParam = stringParam(property, 'size');
    const declaredSize = sizeParam !== null && /^\d+$/.test(sizeParam) ? Number(sizeParam) : NaN;
    const base = {
      index: i + 1,
      filename,
      mimeType,
      size: Number.isSafeInteger(declaredSize) && declaredSize >= 0 ? declaredSize : null,
      url: null,
      base64: null,
      managedUrl: null,
    };
    if (
      property.type === 'binary' ||
      stringParam(property, 'encoding')?.toUpperCase() === 'BASE64'
    ) {
      const base64 = String(value).replace(/\s+/g, '');
      return {
        ...base,
        source: 'inline' as const,
        size: Buffer.byteLength(base64, 'base64'),
        base64,
      };
    }
    const uri = typeof value === 'string' ? value.trim() : '';
    let managed: boolean;
    try {
      const url = new URL(uri);
      managed =
        stringParam(property, 'managed-id') !== null &&
        url.protocol === 'https:' &&
        ICLOUD_HOST.test(url.hostname);
    } catch {
      managed = false;
    }
    if (managed) {
      return { ...base, source: 'icloud' as const, managedUrl: uri };
    }
    return {
      ...base,
      source: 'link' as const,
      filename: filename ?? (uri.split(/[/?#]/).filter(Boolean).at(-1) || null),
      url: uri || null,
    };
  });
}

/** Parse an email-ish `mailto:` value. */
export function personFrom(value: unknown, name: unknown): Person {
  const raw = typeof value === 'string' ? value : null;
  const email = raw ? raw.replace(/^mailto:/i, '') : null;
  return { name: typeof name === 'string' && name !== '' ? name : null, email: email || null };
}

function dateTimeString(component: IcalComponent, property: string): string | null {
  const value = component.getFirstPropertyValue(property);
  if (!(value instanceof ICAL.Time)) return null;
  return value.toJSDate().toISOString().replace('.000Z', 'Z');
}

function detail(
  occurrence: Occurrence,
  series: IcalEvent,
  source: EventSource,
  options: FormatOptions,
): EventDetail {
  const component = occurrence.event.component;
  const organizer = component.getFirstProperty('organizer');
  const transp = component.getFirstPropertyValue('transp');
  const rrule = series.component.getFirstPropertyValue('rrule');
  const url = component.getFirstPropertyValue('url');
  return {
    ...summarise(occurrence, series, source, options),
    description: occurrence.event.description || null,
    url: typeof url === 'string' && url !== '' ? url : null,
    organizer: organizer
      ? personFrom(organizer.getFirstValue(), organizer.getParameter('cn'))
      : null,
    attendees: occurrence.event.attendees.map((attendee) => {
      const status = attendee.getParameter('partstat');
      const role = attendee.getParameter('role');
      return {
        ...personFrom(attendee.getFirstValue(), attendee.getParameter('cn')),
        role: typeof role === 'string' ? role.toLowerCase() : null,
        status: typeof status === 'string' ? status.toLowerCase() : null,
      };
    }),
    recurrenceRule:
      occurrence.recurrenceId === null && rrule instanceof ICAL.Recur ? rrule.toString() : null,
    availability: transp === 'TRANSPARENT' ? 'free' : 'busy',
    categories: component
      .getAllProperties('categories')
      .flatMap((p) => p.getValues() as unknown[])
      .filter((v): v is string => typeof v === 'string'),
    alarms: alarmsOf(component),
    attachments: attachmentsOf(component).map(
      ({ base64: _base64, managedUrl: _managedUrl, ...attachment }) => attachment,
    ),
    created: dateTimeString(component, 'created'),
    lastModified: dateTimeString(component, 'last-modified'),
  };
}

/**
 * One event from a resource. With `recurrenceId` (as returned in a summary), that occurrence;
 * without it, the series itself (its first occurrence and its rule), or the only event.
 */
export function findEvent(
  ics: string,
  source: EventSource,
  recurrenceId: string | undefined,
  options: FormatOptions,
): EventDetail | null {
  const calendar = readCalendar(ics);
  if (!calendar) return null;
  return findInSeries(seriesIn(calendar), source, recurrenceId, options);
}

/**
 * One event from a subscribed calendar's feed, by the id `expandFeed` gave it. Like `findEvent`,
 * `recurrenceId` picks one occurrence.
 */
export function findFeedEvent(
  ics: string,
  source: FeedSource,
  eventId: string,
  recurrenceId: string | undefined,
  options: FormatOptions,
): EventDetail | null {
  const calendar = readCalendar(ics);
  if (!calendar) return null;
  const matching = seriesIn(calendar).filter(
    (series) => feedEventSource(source, series).id === eventId,
  );
  return findInSeries(matching, { ...source, id: eventId }, recurrenceId, options);
}

/** `null` for a malformed event (ical.js throws on one), which callers report as not readable. */
function readableOrNull<T>(read: () => T | null): T | null {
  try {
    return read();
  } catch {
    return null;
  }
}

function findInSeries(
  all: IcalEvent[],
  source: EventSource,
  recurrenceId: string | undefined,
  options: FormatOptions,
): EventDetail | null {
  return readableOrNull(() => {
    const found = locate(all, recurrenceId, options);
    return found === null ? null : detail(found.occurrence, found.series, source, options);
  });
}

/**
 * The VEVENT component of one event, as `findEvent` picks it (the occurrence for `recurrenceId`,
 * otherwise the series). Its attachments are what calendar_read_attachment reads.
 */
export function findEventComponent(
  ics: string,
  recurrenceId: string | undefined,
  options: FormatOptions,
  feed?: { source: FeedSource; eventId: string },
): IcalComponent | null {
  const calendar = readCalendar(ics);
  if (!calendar) return null;
  let all = seriesIn(calendar);
  if (feed !== undefined) {
    all = all.filter((series) => feedEventSource(feed.source, series).id === feed.eventId);
  }
  return readableOrNull(
    () => locate(all, recurrenceId, options)?.occurrence.event.component ?? null,
  );
}

function locate(
  all: IcalEvent[],
  recurrenceId: string | undefined,
  options: FormatOptions,
): { occurrence: Occurrence; series: IcalEvent } | null {
  const [first] = all;
  if (!first) return null;

  if (recurrenceId === undefined) {
    const start = first.startDate;
    return {
      occurrence: {
        event: first,
        start,
        end: endOf(first, start),
        recurrenceId: first.isRecurrenceException() ? first.recurrenceId : null,
      },
      series: first,
    };
  }

  for (const series of all) {
    const fallback = declaredZone(series);
    const matches = (time: IcalTime | null) =>
      time !== null && formatRecurrenceId(time, fallback, options.rangeTimeZone) === recurrenceId;

    if (!series.isRecurring()) {
      if (series.isRecurrenceException() && matches(series.recurrenceId)) {
        const start = series.startDate;
        return {
          occurrence: {
            event: series,
            start,
            end: endOf(series, start),
            recurrenceId: series.recurrenceId,
          },
          series,
        };
      }
      continue;
    }

    const iterator = iteratorOf(series);
    for (let step = 0; step < MAX_RECURRENCE_STEPS; step++) {
      const next = iterator.next();
      if (!next) break;
      if (matches(next)) {
        return { occurrence: occurrenceAt(series, next), series };
      }
      // recurrenceId is either a date or a UTC instant; once past it, stop.
      if (formatRecurrenceId(next, fallback, options.rangeTimeZone) > recurrenceId) break;
    }
  }
  return null;
}
