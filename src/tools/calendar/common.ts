import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import type { ToolContext } from '../../mcp/context.js';
import { AttachmentError } from '../attachment/content.js';
import { errorResult } from '../result.js';
import { writeErrorResult } from '../write.js';
import { CalDavError, type CalDavClient, type CalendarCollection } from './caldav.js';
import { CalendarEditError } from './edit.js';
import { FeedError } from './feed.js';

/** Helpers shared by the calendar read and write tools. */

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

export function eventUrl(home: string, eventId: string): { calendarId: string; url: string } {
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

export function calendarJson(c: CalendarCollection) {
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

/**
 * Every address that is the account owner: the CalDAV principal's addresses plus any the caller
 * names. Only fetched when some event has attendees, to save a request.
 */
export async function ownerEmails(
  caldav: CalDavClient,
  extra: string[] = [],
): Promise<Set<string>> {
  const info = await caldav.principalInfo();
  return new Set([...info.emails, ...extra].map((e) => e.trim().toLowerCase()));
}

export async function run(context: ToolContext, tool: string, body: () => Promise<CallToolResult>) {
  try {
    return await body();
  } catch (error) {
    const refused = writeErrorResult(error);
    if (refused) return refused;
    if (error instanceof CalendarEditError || error instanceof AttachmentError) {
      return errorResult(error.message);
    }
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
