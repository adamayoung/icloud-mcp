import type { CalDavClient, CalendarCollection } from '../calendar/caldav.js';
import { findEvent } from '../calendar/events.js';
import { calendarIdOf, resourceNameOf } from '../calendar/index.js';
import {
  mailboxState,
  messagesInUidRange,
  type MailboxState,
  type NewMessage,
} from '../mail/operations.js';
import type { ImapSession } from '../mail/session.js';
import type { ChangeCursor } from './cursor.js';

/**
 * How each folder or calendar compares with the cursor:
 * - `baseline`: not in the cursor (first call, or newly asked for). Nothing reported; the new
 *   cursor starts tracking it from now.
 * - `reset`: iCloud can no longer compare (UIDVALIDITY changed, or the sync token expired). The
 *   new cursor starts again from now; anything in between can't be reported.
 * - `ok`: compared normally.
 * - `untracked`: iCloud gave the calendar no sync token, so changes can't be tracked. Subscribed
 *   (webcal) calendars are always untracked: iCloud holds only a link to their feed.
 */
export type TrackState = 'baseline' | 'reset' | 'ok' | 'untracked';

export interface FolderChanges {
  folder: string;
  state: TrackState;
  /** Messages that arrived since the cursor (0 unless `state` is `ok`). */
  newCount: number;
  /** The newest of them, up to `limit`. */
  messages: NewMessage[];
  truncated: boolean;
}

const own = <T>(record: Record<string, T> | undefined, key: string): T | undefined =>
  record !== undefined && Object.hasOwn(record, key) ? record[key] : undefined;

/** New mail per folder since the cursor, plus each folder's state for the next cursor. */
export async function mailChanges(
  session: ImapSession,
  folders: string[],
  cursor: ChangeCursor | undefined,
  limit: number,
): Promise<{ folders: FolderChanges[]; next: NonNullable<ChangeCursor['mail']> }> {
  const results: FolderChanges[] = [];
  const next: NonNullable<ChangeCursor['mail']> = {};
  for (const folder of folders) {
    const now: MailboxState = await mailboxState(session, folder);
    next[folder] = { v: now.uidValidity, n: now.uidNext };
    const before = own(cursor?.mail, folder);
    const empty = { folder, newCount: 0, messages: [], truncated: false };
    if (before === undefined) {
      results.push({ ...empty, state: 'baseline' });
    } else if (before.v !== now.uidValidity) {
      results.push({ ...empty, state: 'reset' });
    } else if (now.uidNext <= before.n) {
      // Nothing new: skip selecting the folder at all.
      results.push({ ...empty, state: 'ok' });
    } else {
      const found = await messagesInUidRange(session, folder, before.n, now.uidNext, limit);
      results.push({
        folder,
        state: 'ok',
        newCount: found.total,
        messages: found.messages,
        truncated: found.total > found.messages.length,
      });
    }
  }
  return { folders: results, next };
}

export interface ChangedEvent {
  /** Event id for calendar_get_event. */
  id: string;
  /** `added` if the event was created after the cursor was issued, else `updated`. */
  change: 'added' | 'updated';
  title: string | null;
  start: string;
  end: string;
  allDay: boolean;
  recurring: boolean;
  lastModified: string | null;
}

export interface CalendarChanges {
  calendarId: string;
  name: string | null;
  state: TrackState;
  /** Events added or changed since the cursor. */
  changedCount: number;
  /** Events removed since the cursor (ids only: they no longer exist to read). */
  removedCount: number;
  changed: ChangedEvent[];
  removed: string[];
  truncated: boolean;
}

export interface CalendarChangeOptions {
  limit: number;
  timeZone: string | undefined;
}

/** Event adds, edits and removals per calendar since the cursor, via RFC 6578 sync-collection. */
export async function calendarChanges(
  client: CalDavClient,
  calendars: CalendarCollection[],
  cursor: ChangeCursor | undefined,
  options: CalendarChangeOptions,
): Promise<{
  calendars: CalendarChanges[];
  removedCalendars: string[];
  next: NonNullable<ChangeCursor['cal']>;
}> {
  const results: CalendarChanges[] = [];
  const next: NonNullable<ChangeCursor['cal']> = {};
  const issuedAt = cursor?.t ?? Date.now();

  for (const calendar of calendars) {
    const calendarId = calendarIdOf(calendar.url);
    const before = own(cursor?.cal, calendarId);
    const base = {
      calendarId,
      name: calendar.displayName,
      changedCount: 0,
      removedCount: 0,
      changed: [],
      removed: [],
      truncated: false,
    };
    if (calendar.syncToken === null) {
      // Without a token we can't track this calendar; say so rather than guess.
      results.push({ ...base, state: 'untracked' });
      continue;
    }
    if (before === undefined) {
      next[calendarId] = calendar.syncToken;
      results.push({ ...base, state: 'baseline' });
      continue;
    }
    if (before === calendar.syncToken) {
      next[calendarId] = before;
      results.push({ ...base, state: 'ok' });
      continue;
    }

    const sync = await client.syncCollection(calendar.url, before);
    if (sync.expired) {
      next[calendarId] = calendar.syncToken;
      results.push({ ...base, state: 'reset' });
      continue;
    }
    next[calendarId] = sync.token;

    const changedUrls = sync.changed.filter((url) => url.endsWith('.ics'));
    const removedIds = sync.removed
      .filter((url) => url.endsWith('.ics'))
      .map((url) => `${calendarId}/${resourceNameOf(url)}`);
    const objects = await client.multiget(calendar.url, changedUrls.slice(0, options.limit));
    const changed = objects.flatMap((object): ChangedEvent[] => {
      const id = `${calendarId}/${resourceNameOf(object.url)}`;
      const event = findEvent(
        object.data,
        { id, calendarId, calendarName: calendar.displayName },
        undefined,
        { displayTimeZone: options.timeZone, rangeTimeZone: options.timeZone ?? 'UTC' },
      );
      if (!event) return [];
      const created = event.created === null ? Number.NaN : Date.parse(event.created);
      return [
        {
          id,
          change: created >= issuedAt ? 'added' : 'updated',
          title: event.title,
          start: event.start,
          end: event.end,
          allDay: event.allDay,
          recurring: event.recurring,
          lastModified: event.lastModified,
        },
      ];
    });

    results.push({
      ...base,
      state: 'ok',
      changedCount: changedUrls.length,
      removedCount: removedIds.length,
      changed,
      removed: removedIds.slice(0, options.limit),
      truncated: changedUrls.length > options.limit || removedIds.length > options.limit,
    });
  }

  const current = new Set(calendars.map((c) => calendarIdOf(c.url)));
  const removedCalendars = Object.keys(cursor?.cal ?? {}).filter((id) => !current.has(id));
  return { calendars: results, removedCalendars, next };
}
