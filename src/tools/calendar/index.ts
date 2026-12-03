import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import { CalDavClient, CalDavError, type CalendarCollection, type FetchFn } from './caldav.js';
import {
  expandEvents,
  expandFeed,
  feedOwnerOf,
  findEvent,
  findFeedEvent,
  myResponse,
  type Attendance,
  type EventDetail,
  type ExpandedEvent,
  type ExpandOptions,
} from './events.js';
import { createFeedFetcher, FeedError, type FeedFetcher } from './feed.js';
import { findFreeSlots, minutesBetween, parseClockTime } from './freeSlots.js';
import { formatInstant, isValidTimeZone, parseInstant } from './time.js';

/**
 * iCloud Calendar tools (CalDAV, caldav.icloud.com). Read-only: the client only sends PROPFIND
 * and REPORT, and authenticates every call with `context.credentials`.
 */

const DAY_MS = 24 * 60 * 60 * 1000;
const MAX_RANGE_DAYS = 366;
const DEFAULT_LIMIT = 250;
const MAX_LIMIT = 1000;
const CALENDAR_CONCURRENCY = 4;

const READ_ONLY = { readOnlyHint: true, destructiveHint: false, openWorldHint: true } as const;
const WEEKDAYS = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'] as const;
const HH_MM_PATTERN = /^(?:[01]\d|2[0-3]):[0-5]\d$|^24:00$/;

export interface CalendarToolsOptions {
  /** Injected for tests; defaults to global `fetch`. */
  fetch?: FetchFn;
  /** Defaults to `https://caldav.icloud.com/`. */
  baseUrl?: string;
  /** Fetches subscribed calendars' feeds. Injected for tests; defaults to `createFeedFetcher()`. */
  fetchFeed?: FeedFetcher;
}

const SEGMENT = /^[^/\\]{1,255}$/;
const isSafeSegment = (s: string) => SEGMENT.test(s) && s !== '.' && s !== '..';

/** Last path segment of a collection URL, used as the calendar's id. */
export function calendarIdOf(url: string): string {
  const segments = new URL(url).pathname.split('/').filter(Boolean);
  return decodeURIComponent(segments.at(-1) ?? '');
}

/** Last path segment of an object URL, e.g. `event.ics`. */
export function resourceNameOf(url: string): string {
  return decodeURIComponent(new URL(url).pathname.split('/').filter(Boolean).at(-1) ?? '');
}

function eventUrl(home: string, eventId: string): { calendarId: string; url: string } {
  const slash = eventId.indexOf('/');
  const calendarId = eventId.slice(0, slash);
  const resource = eventId.slice(slash + 1);
  if (slash <= 0 || !isSafeSegment(calendarId) || !isSafeSegment(resource)) {
    throw new CalDavError(`Invalid event id: ${eventId}`);
  }
  return {
    calendarId,
    url: new URL(`${encodeURIComponent(calendarId)}/${encodeURIComponent(resource)}`, home).href,
  };
}

export const holdsEvents = (c: CalendarCollection) =>
  c.components.length === 0 || c.components.includes('VEVENT');

function calendarJson(c: CalendarCollection) {
  return {
    id: calendarIdOf(c.url),
    name: c.displayName,
    description: c.description,
    color: c.color,
    timeZone: c.timeZone,
    readOnly: c.readOnly,
    subscribed: c.subscription !== null,
  };
}

/** A calendar whose events couldn't be read this time, e.g. a subscription feed that failed. */
export interface UnavailableCalendar {
  calendarId: string;
  name: string | null;
  reason: string;
}

/** Events plus the calendars that were skipped. */
export interface CollectedEvents {
  events: ExpandedEvent[];
  unavailable: UnavailableCalendar[];
}

/** The feed of a subscribed calendar, or a FeedError saying why it can't be read. */
async function readFeed(fetchFeed: FeedFetcher, calendar: CalendarCollection): Promise<string> {
  const feed = calendar.subscription?.feed;
  if (!feed) throw new FeedError('iCloud did not return the subscribed calendar’s feed address');
  return fetchFeed(feed);
}

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>) {
  const results: R[] = new Array<R>(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index]!);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

const timeZoneArg = z
  .string()
  .refine(isValidTimeZone, 'Must be an IANA time zone such as Europe/London')
  .optional()
  .describe(
    'IANA time zone (e.g. Europe/London) to show times in, and to read dates and times without an ' +
      'offset in. Defaults to each event’s own zone for display and UTC for input.',
  );

const rangeStartArg = z
  .string()
  .max(64)
  .describe('Range start, inclusive: ISO 8601 date (2026-12-03) or date-time.');
const rangeEndArg = z
  .string()
  .max(64)
  .describe(
    'Range end, exclusive: ISO 8601 date or date-time. A date means the start of that day, so ' +
      'use the next day to include a whole day.',
  );
const calendarIdsArg = z
  .array(z.string().max(255))
  .max(100)
  .optional()
  .describe('Calendar ids from calendar_list_calendars. Defaults to all calendars.');
const myEmailsArg = z
  .array(z.email().max(254))
  .max(20)
  .optional()
  .describe(
    'Other email addresses that are you, used to find your reply (`myResponse`) on invitations, ' +
      'e.g. a work address that a subscribed work calendar invites you as. Your iCloud ' +
      'addresses are always included, and a subscribed calendar’s owner is usually inferred.',
  );

/**
 * Every address that is the account owner: the CalDAV principal's addresses plus any the caller
 * names. Only fetched when some event has attendees, to save a request.
 */
async function ownerEmails(caldav: CalDavClient, extra: string[] = []): Promise<Set<string>> {
  const info = await caldav.principalInfo();
  return new Set([...info.emails, ...extra].map((e) => e.trim().toLowerCase()));
}

/** Fill in `myResponse` on every invitation. */
async function resolveResponses(
  caldav: CalDavClient,
  events: ExpandedEvent[],
  extra: string[] | undefined,
) {
  if (!events.some((e) => e.attendance.attendees.length > 0)) return;
  const me = await ownerEmails(caldav, extra);
  for (const e of events) e.event.myResponse = myResponse(e.attendance, me);
}

/** Parse and bound a tool's range, or say what's wrong with it. */
function parseRange(
  startArg: string,
  endArg: string,
  zone: string,
): { start: number; end: number } | string {
  const start = parseInstant(startArg, zone);
  const end = parseInstant(endArg, zone);
  if (start === undefined || end === undefined) {
    return (
      'start and end must be ISO 8601 dates (2026-12-03) or date-times ' +
      '(2026-12-03T09:00, optionally with Z or an offset)'
    );
  }
  if (end <= start) return 'end must be after start';
  if (end - start > MAX_RANGE_DAYS * DAY_MS) {
    return `The range can span at most ${MAX_RANGE_DAYS} days`;
  }
  return { start, end };
}

/**
 * Every occurrence overlapping `[start, end)` in the chosen calendars (all by default), sorted by
 * start then title. Returns an error message for unknown calendar ids.
 */
async function collectEvents(
  caldav: CalDavClient,
  fetchFeed: FeedFetcher,
  calendarIds: string[] | undefined,
  start: number,
  end: number,
  options: ExpandOptions & { myEmails?: string[] },
): Promise<CollectedEvents | string> {
  const all = (await caldav.listCalendars()).filter(holdsEvents);
  const byId = new Map(all.map((c) => [calendarIdOf(c.url), c]));
  let selected = all;
  if (calendarIds !== undefined) {
    const unknown = calendarIds.filter((id) => !byId.has(id));
    if (unknown.length > 0) return `Unknown calendar id(s): ${unknown.join(', ')}`;
    selected = all.filter((c) => calendarIds.includes(calendarIdOf(c.url)));
  }

  const unavailable: UnavailableCalendar[] = [];
  const perCalendar = await mapLimit(selected, CALENDAR_CONCURRENCY, async (cal) => {
    const calendarId = calendarIdOf(cal.url);
    if (cal.subscription) {
      // A feed that fails shouldn't hide every other calendar: skip it and say so.
      try {
        const ics = await readFeed(fetchFeed, cal);
        return expandFeed(ics, { calendarId, calendarName: cal.displayName }, start, end, options);
      } catch (error) {
        if (!(error instanceof FeedError)) throw error;
        unavailable.push({ calendarId, name: cal.displayName, reason: error.message });
        return [];
      }
    }
    const objects = await caldav.queryEvents(cal.url, start, end);
    return objects.flatMap((object) =>
      expandEvents(
        object.data,
        {
          id: `${calendarId}/${resourceNameOf(object.url)}`,
          calendarId,
          calendarName: cal.displayName,
        },
        start,
        end,
        options,
      ),
    );
  });

  const events = perCalendar
    .flat()
    .sort(
      (a, b) =>
        a.startEpoch - b.startEpoch || (a.event.title ?? '').localeCompare(b.event.title ?? ''),
    );
  await resolveResponses(caldav, events, options.myEmails);
  return { events, unavailable };
}

/** `{ unavailableCalendars }` when some calendars were skipped, to spread into a result. */
const unavailableJson = (unavailable: UnavailableCalendar[]) =>
  unavailable.length > 0 ? { unavailableCalendars: unavailable } : {};

function attendanceOfDetail(event: EventDetail, feedOwner: string | null): Attendance {
  const lower = (email: string | null) => email?.trim().toLowerCase() || null;
  return {
    organizer: lower(event.organizer?.email ?? null),
    attendees: event.attendees.flatMap((a) => {
      const email = lower(a.email);
      return email === null ? [] : [{ email, status: a.status ?? 'needs-action' }];
    }),
    feedOwner,
  };
}

async function run(context: ToolContext, tool: string, body: () => Promise<CallToolResult>) {
  try {
    return await body();
  } catch (error) {
    if (error instanceof FeedError) {
      context.logger.warn('calendar feed failed', { tool, reason: error.message });
      return errorResult(error.message);
    }
    if (error instanceof CalDavError) {
      if (error.isAuthFailure) context.reportAuthFailure();
      context.logger.warn('calendar tool failed', { tool, status: error.status, error });
      return errorResult(error.message);
    }
    context.logger.error('calendar tool crashed', { tool, error });
    return errorResult('Calendar request failed unexpectedly');
  }
}

export function createCalendarTools(options: CalendarToolsOptions = {}): ToolModule {
  return {
    name: 'calendar',
    register(server, context) {
      const client = () =>
        new CalDavClient(context.credentials, { fetch: options.fetch, baseUrl: options.baseUrl });
      const fetchFeed = options.fetchFeed ?? createFeedFetcher();

      server.registerTool(
        'calendar_list_calendars',
        {
          title: 'List calendars',
          description:
            'List the iCloud calendars that hold events, with the id to pass to the other ' +
            'calendar tools. Includes subscribed calendars (`subscribed: true`, e.g. a work ' +
            'Google Calendar added by URL), whose events the other tools read from the feed.',
          annotations: READ_ONLY,
        },
        () =>
          run(context, 'calendar_list_calendars', async () => {
            const calendars = (await client().listCalendars()).filter(holdsEvents);
            return jsonResult({ calendars: calendars.map(calendarJson) });
          }),
      );

      server.registerTool(
        'calendar_list_events',
        {
          title: 'List events',
          description:
            'List event occurrences overlapping a date range, across all calendars or the ones ' +
            'given. Recurring events are expanded into one entry per occurrence. Sorted by start. ' +
            'Each invitation has `myResponse`: your reply (`accepted`, `tentative` for maybe, ' +
            '`declined`, `needs-action` if unanswered, or `organizer`); it is null for events ' +
            `that are not invitations. The range can span up to ${MAX_RANGE_DAYS} days.`,
          inputSchema: {
            start: rangeStartArg,
            end: rangeEndArg,
            calendarIds: calendarIdsArg,
            timeZone: timeZoneArg,
            myEmails: myEmailsArg,
            limit: z
              .number()
              .int()
              .min(1)
              .max(MAX_LIMIT)
              .optional()
              .describe(`Maximum occurrences to return (default ${DEFAULT_LIMIT}).`),
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run(context, 'calendar_list_events', async () => {
            const inputZone = args.timeZone ?? 'UTC';
            const range = parseRange(args.start, args.end, inputZone);
            if (typeof range === 'string') return errorResult(range);
            const { start, end } = range;

            const collected = await collectEvents(
              client(),
              fetchFeed,
              args.calendarIds,
              start,
              end,
              { displayTimeZone: args.timeZone, rangeTimeZone: inputZone, myEmails: args.myEmails },
            );
            if (typeof collected === 'string') return errorResult(collected);
            const sorted = collected.events;
            const limit = args.limit ?? DEFAULT_LIMIT;
            return jsonResult({
              range: { start: new Date(start).toISOString(), end: new Date(end).toISOString() },
              count: Math.min(sorted.length, limit),
              truncated: sorted.length > limit,
              events: sorted.slice(0, limit).map((e) => e.event),
              ...unavailableJson(collected.unavailable),
            });
          }),
      );

      server.registerTool(
        'calendar_search_events',
        {
          title: 'Search events',
          description:
            'Find event occurrences in a date range whose title, location, notes, organizer, ' +
            'attendees (names or email addresses) or categories contain the query ' +
            '(case-insensitive). Searches all calendars or the ones given; recurring events are ' +
            'expanded and each matching occurrence is returned, sorted by start. Results have the ' +
            `same shape as calendar_list_events. The range can span up to ${MAX_RANGE_DAYS} days.`,
          inputSchema: {
            query: z
              .string()
              .trim()
              .min(1)
              .max(256)
              .describe('Text to look for, e.g. "dentist" or "alex@example.com".'),
            start: rangeStartArg,
            end: rangeEndArg,
            calendarIds: calendarIdsArg,
            timeZone: timeZoneArg,
            myEmails: myEmailsArg,
            limit: z
              .number()
              .int()
              .min(1)
              .max(MAX_LIMIT)
              .optional()
              .describe(`Maximum occurrences to return (default ${DEFAULT_LIMIT}).`),
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run(context, 'calendar_search_events', async () => {
            const inputZone = args.timeZone ?? 'UTC';
            const range = parseRange(args.start, args.end, inputZone);
            if (typeof range === 'string') return errorResult(range);

            const collected = await collectEvents(
              client(),
              fetchFeed,
              args.calendarIds,
              range.start,
              range.end,
              {
                displayTimeZone: args.timeZone,
                rangeTimeZone: inputZone,
                text: args.query,
                myEmails: args.myEmails,
              },
            );
            if (typeof collected === 'string') return errorResult(collected);
            const found = collected.events;

            const limit = args.limit ?? DEFAULT_LIMIT;
            return jsonResult({
              query: args.query,
              range: {
                start: new Date(range.start).toISOString(),
                end: new Date(range.end).toISOString(),
              },
              count: Math.min(found.length, limit),
              truncated: found.length > limit,
              events: found.slice(0, limit).map((e) => e.event),
              ...unavailableJson(collected.unavailable),
            });
          }),
      );

      server.registerTool(
        'calendar_find_free_slots',
        {
          title: 'Find free time',
          description:
            'Find free time of at least `durationMinutes` in a date range, inside working hours, ' +
            'across all calendars or the ones given. Busy time is every event occurrence except ' +
            'ones marked free (TRANSP:TRANSPARENT) or cancelled, so a busy all-day event such ' +
            'as annual leave blocks its whole day; set `includeAllDayEvents` to false to ignore ' +
            'all-day events. Invitations you declined never block. Invitations you answered ' +
            'maybe (tentative) do not block either, unless `tentativeIsBusy` is true: a slot ' +
            'they overlap lists them in `tentativeOverlaps`, so you can decide whether to skip ' +
            'them. Unanswered invitations block. Each slot is a whole free gap (not chopped ' +
            'into `durationMinutes` pieces), with times in `timeZone`.',
          inputSchema: {
            start: rangeStartArg,
            end: rangeEndArg,
            durationMinutes: z
              .number()
              .int()
              .min(5)
              .max(1440)
              .describe('Shortest free slot worth returning, in minutes.'),
            timeZone: z
              .string()
              .refine(isValidTimeZone, 'Must be an IANA time zone such as Europe/London')
              .describe(
                'IANA time zone (e.g. Europe/London) that working hours, dates and date-times ' +
                  'without an offset are read in, and that slots are shown in.',
              ),
            calendarIds: calendarIdsArg,
            workdayStart: z
              .string()
              .regex(HH_MM_PATTERN, 'Must be HH:MM, e.g. 09:00')
              .default('09:00')
              .describe('Start of the working day, HH:MM local time. 00:00 for the whole day.'),
            workdayEnd: z
              .string()
              .regex(HH_MM_PATTERN, 'Must be HH:MM, e.g. 17:30')
              .default('17:00')
              .describe('End of the working day, HH:MM local time. 24:00 for midnight.'),
            workingDays: z
              .array(z.enum(WEEKDAYS))
              .min(1)
              .max(7)
              .default(['mon', 'tue', 'wed', 'thu', 'fri'])
              .describe('Days of the week to look in. Defaults to Monday to Friday.'),
            includeAllDayEvents: z
              .boolean()
              .default(true)
              .describe(
                'Count busy all-day events (leave, trips) as blocking the whole day. All-day ' +
                  'events marked free, such as most birthdays and holidays, never block. Set to ' +
                  'false to ignore all-day events entirely.',
              ),
            tentativeIsBusy: z
              .boolean()
              .default(false)
              .describe(
                'Count invitations you answered maybe as busy. By default they don’t block and ' +
                  'are listed on the slots they overlap instead.',
              ),
            myEmails: myEmailsArg,
            limit: z
              .number()
              .int()
              .min(1)
              .max(500)
              .default(50)
              .describe('Maximum slots to return.'),
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run(context, 'calendar_find_free_slots', async () => {
            const dayStart = parseClockTime(args.workdayStart);
            const dayEnd = parseClockTime(args.workdayEnd);
            if (dayStart === undefined || dayEnd === undefined || dayEnd <= dayStart) {
              return errorResult('workdayEnd must be after workdayStart (HH:MM, 00:00 to 24:00)');
            }
            const range = parseRange(args.start, args.end, args.timeZone);
            if (typeof range === 'string') return errorResult(range);

            const collected = await collectEvents(
              client(),
              fetchFeed,
              args.calendarIds,
              range.start,
              range.end,
              {
                displayTimeZone: args.timeZone,
                rangeTimeZone: args.timeZone,
                myEmails: args.myEmails,
              },
            );
            if (typeof collected === 'string') return errorResult(collected);

            const candidates = collected.events.filter(
              (e) => e.busy && (args.includeAllDayEvents || !e.event.allDay),
            );
            const declined = candidates.filter((e) => e.event.myResponse === 'declined');
            const tentative = args.tentativeIsBusy
              ? []
              : candidates.filter((e) => e.event.myResponse === 'tentative');
            const blocking = candidates.filter(
              (e) => !declined.includes(e) && !tentative.includes(e),
            );
            const { slots, truncated } = findFreeSlots({
              rangeStart: range.start,
              rangeEnd: range.end,
              durationMs: args.durationMinutes * 60_000,
              timeZone: args.timeZone,
              workingHours: {
                dayStart,
                dayEnd,
                days: new Set(args.workingDays.map((d) => WEEKDAYS.indexOf(d))),
              },
              busy: blocking.map((e) => ({ start: e.startEpoch, end: e.endEpoch })),
              limit: args.limit,
            });

            return jsonResult({
              range: {
                start: formatInstant(range.start, args.timeZone),
                end: formatInstant(range.end, args.timeZone),
              },
              timeZone: args.timeZone,
              durationMinutes: args.durationMinutes,
              workingHours: {
                start: args.workdayStart,
                end: args.workdayEnd,
                days: args.workingDays,
              },
              busyEvents: blocking.length,
              declinedEvents: declined.length,
              tentativeEvents: tentative.length,
              count: slots.length,
              truncated,
              slots: slots.map((slot) => {
                const overlaps = tentative.filter(
                  (e) => e.startEpoch < slot.end && e.endEpoch > slot.start,
                );
                return {
                  start: formatInstant(slot.start, args.timeZone),
                  end: formatInstant(slot.end, args.timeZone),
                  minutes: minutesBetween(slot),
                  ...(overlaps.length > 0
                    ? {
                        tentativeOverlaps: overlaps.map((e) => ({
                          id: e.event.id,
                          recurrenceId: e.event.recurrenceId,
                          title: e.event.title,
                          calendarName: e.event.calendarName,
                          start: e.event.start,
                          end: e.event.end,
                        })),
                      }
                    : {}),
                };
              }),
              // Busy time in these calendars was not considered.
              ...unavailableJson(collected.unavailable),
            });
          }),
      );

      server.registerTool(
        'calendar_get_event',
        {
          title: 'Get event',
          description:
            'Get one event in full: description, attendees, organizer, recurrence rule and more. ' +
            'For one occurrence of a recurring event, pass the recurrenceId from ' +
            'calendar_list_events; without it you get the series.',
          inputSchema: {
            eventId: z.string().describe('The event id from calendar_list_events.'),
            recurrenceId: z
              .string()
              .optional()
              .describe('The occurrence’s recurrenceId from calendar_list_events.'),
            timeZone: timeZoneArg,
            myEmails: myEmailsArg,
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run(context, 'calendar_get_event', async () => {
            const caldav = client();
            const home = await caldav.calendarHome();
            const { calendarId, url } = eventUrl(home, args.eventId);
            const calendars = await caldav.listCalendars();
            const calendar = calendars.find((c) => calendarIdOf(c.url) === calendarId);
            const calendarName = calendar?.displayName ?? null;
            const format = {
              displayTimeZone: args.timeZone,
              rangeTimeZone: args.timeZone ?? 'UTC',
            };

            let event: EventDetail | null;
            let feedOwner: string | null = null;
            if (calendar?.subscription) {
              const ics = await readFeed(fetchFeed, calendar);
              feedOwner = feedOwnerOf(ics);
              event = findFeedEvent(
                ics,
                { calendarId, calendarName },
                args.eventId,
                args.recurrenceId,
                format,
              );
              if (!event && args.recurrenceId === undefined) {
                return errorResult(`No event with id ${args.eventId}`);
              }
            } else {
              const object = await caldav.getObject(url);
              if (!object) return errorResult(`No event with id ${args.eventId}`);
              event = findEvent(
                object.data,
                { id: args.eventId, calendarId, calendarName },
                args.recurrenceId,
                format,
              );
            }
            if (!event) {
              return errorResult(
                args.recurrenceId === undefined
                  ? `Event ${args.eventId} has no readable VEVENT`
                  : `Event ${args.eventId} has no occurrence ${args.recurrenceId}`,
              );
            }
            if (event.attendees.length > 0) {
              const me = await ownerEmails(caldav, args.myEmails);
              event.myResponse = myResponse(attendanceOfDetail(event, feedOwner), me);
            }
            return jsonResult({ event });
          }),
      );
    },
  };
}

export const calendarTools: ToolModule = createCalendarTools();
