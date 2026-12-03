import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import { CalDavClient, CalDavError, type CalendarCollection, type FetchFn } from './caldav.js';
import { expandEvents, findEvent, type ExpandedEvent, type FormatOptions } from './events.js';
import { isValidTimeZone, parseInstant } from './time.js';

/**
 * iCloud Calendar tools (CalDAV, caldav.icloud.com). Read-only: the client only sends PROPFIND
 * and REPORT, and authenticates every call with `context.credentials`.
 */

const DAY_MS = 24 * 60 * 60 * 1000;
const MAX_RANGE_DAYS = 366;
const DEFAULT_LIMIT = 250;
const MAX_LIMIT = 1000;
const CALENDAR_CONCURRENCY = 4;

export interface CalendarToolsOptions {
  /** Injected for tests; defaults to global `fetch`. */
  fetch?: FetchFn;
  /** Defaults to `https://caldav.icloud.com/`. */
  baseUrl?: string;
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
  };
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

async function run(context: ToolContext, tool: string, body: () => Promise<CallToolResult>) {
  try {
    return await body();
  } catch (error) {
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

      server.registerTool(
        'calendar_list_calendars',
        {
          title: 'List calendars',
          description:
            'List the iCloud calendars that hold events, with the id to pass to the other ' +
            'calendar tools.',
          annotations: { readOnlyHint: true, openWorldHint: true },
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
            `The range can span up to ${MAX_RANGE_DAYS} days.`,
          inputSchema: {
            start: z
              .string()
              .describe('Range start, inclusive: ISO 8601 date (2026-12-03) or date-time.'),
            end: z
              .string()
              .describe(
                'Range end, exclusive: ISO 8601 date or date-time. A date means the start of ' +
                  'that day, so use the next day to include a whole day.',
              ),
            calendarIds: z
              .array(z.string())
              .optional()
              .describe('Calendar ids from calendar_list_calendars. Defaults to all calendars.'),
            timeZone: timeZoneArg,
            limit: z
              .number()
              .int()
              .min(1)
              .max(MAX_LIMIT)
              .optional()
              .describe(`Maximum occurrences to return (default ${DEFAULT_LIMIT}).`),
          },
          annotations: { readOnlyHint: true, openWorldHint: true },
        },
        (args) =>
          run(context, 'calendar_list_events', async () => {
            const inputZone = args.timeZone ?? 'UTC';
            const start = parseInstant(args.start, inputZone);
            const end = parseInstant(args.end, inputZone);
            if (start === undefined || end === undefined) {
              return errorResult(
                'start and end must be ISO 8601 dates (2026-12-03) or date-times ' +
                  '(2026-12-03T09:00, optionally with Z or an offset)',
              );
            }
            if (end <= start) return errorResult('end must be after start');
            if (end - start > MAX_RANGE_DAYS * DAY_MS) {
              return errorResult(`The range can span at most ${MAX_RANGE_DAYS} days`);
            }

            const caldav = client();
            const all = (await caldav.listCalendars()).filter(holdsEvents);
            const byId = new Map(all.map((c) => [calendarIdOf(c.url), c]));
            let selected = all;
            if (args.calendarIds !== undefined) {
              const unknown = args.calendarIds.filter((id) => !byId.has(id));
              if (unknown.length > 0) {
                return errorResult(`Unknown calendar id(s): ${unknown.join(', ')}`);
              }
              selected = args.calendarIds.map((id) => byId.get(id)!);
            }

            const format: FormatOptions = {
              displayTimeZone: args.timeZone,
              rangeTimeZone: inputZone,
            };
            const perCalendar = await mapLimit(selected, CALENDAR_CONCURRENCY, async (cal) => {
              const calendarId = calendarIdOf(cal.url);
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
                  format,
                ),
              );
            });

            const sorted = perCalendar
              .flat()
              .sort(
                (a: ExpandedEvent, b: ExpandedEvent) =>
                  a.startEpoch - b.startEpoch ||
                  (a.event.title ?? '').localeCompare(b.event.title ?? ''),
              );
            const limit = args.limit ?? DEFAULT_LIMIT;
            return jsonResult({
              range: { start: new Date(start).toISOString(), end: new Date(end).toISOString() },
              count: Math.min(sorted.length, limit),
              truncated: sorted.length > limit,
              events: sorted.slice(0, limit).map((e) => e.event),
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
          },
          annotations: { readOnlyHint: true, openWorldHint: true },
        },
        (args) =>
          run(context, 'calendar_get_event', async () => {
            const caldav = client();
            const home = await caldav.calendarHome();
            const { calendarId, url } = eventUrl(home, args.eventId);
            const object = await caldav.getObject(url);
            if (!object) return errorResult(`No event with id ${args.eventId}`);

            const event = findEvent(
              object.data,
              { id: args.eventId, calendarId, calendarName: null },
              args.recurrenceId,
              { displayTimeZone: args.timeZone, rangeTimeZone: args.timeZone ?? 'UTC' },
            );
            if (!event) {
              return errorResult(
                args.recurrenceId === undefined
                  ? `Event ${args.eventId} has no readable VEVENT`
                  : `Event ${args.eventId} has no occurrence ${args.recurrenceId}`,
              );
            }
            return jsonResult({ event });
          }),
      );
    },
  };
}

export const calendarTools: ToolModule = createCalendarTools();
