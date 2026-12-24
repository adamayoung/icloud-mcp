import { randomUUID } from 'node:crypto';
import type { McpServer } from '@modelcontextprotocol/server';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import { confirmToken, confirmWrite, DESTRUCTIVE_WRITE, WRITE } from '../write.js';
import { UnconfirmedWriteError, type CalDavClient, type CalendarCollection } from './caldav.js';
import { calendarIdOf, eventUrl, holdsEvents, ownerEmails, run } from './common.js';
import {
  CalendarEditError,
  changesBetween,
  newEventIcs,
  repliedIcs,
  updatedEventIcs,
  viewOf,
  withoutOccurrence,
  type EventFields,
  type EventView,
  type Reply,
} from './edit.js';
import {
  findEvent,
  parseCalendarObject,
  personFrom,
  type EventDetail,
  type EventSource,
  type FormatOptions,
} from './events.js';
import { isValidTimeZone } from './time.js';

/**
 * Calendar write tools: create, update and delete the user's own events, and reply to
 * invitations. Each goes through `confirmWrite`: the first call returns a preview and changes
 * nothing; the PUT or DELETE happens only on the confirmed second call, conditional on the ETag
 * the preview read. Subscribed and read-only calendars are refused.
 */

export interface CalendarWriteDeps {
  client: () => CalDavClient;
  /** Injected for tests. */
  now?: () => Date;
  newUid?: () => string;
}

const MAX_ALARM_MINUTES = 4 * 7 * 24 * 60;

const eventIdArg = z.string().max(600).describe('The event id from calendar_list_events.');
const recurrenceIdArg = z
  .string()
  .max(64)
  .optional()
  .describe(
    'The occurrence’s recurrenceId from calendar_list_events, to change only that occurrence of ' +
      'a recurring event. Leave out to change the whole series (or a one-off event).',
  );
const timeZoneArg = z
  .string()
  .refine(isValidTimeZone, 'Must be an IANA time zone such as Europe/London')
  .optional();
const titleArg = z.string().trim().min(1).max(500);
const timeArg = z.string().max(64);
const locationArg = z.string().max(1000);
const descriptionArg = z.string().max(10_000);
const availabilityArg = z.enum(['busy', 'free']);
const alarmsArg = z
  .array(z.number().int().min(0).max(MAX_ALARM_MINUTES))
  .max(5)
  .describe(
    'Reminders, as minutes before the start (0 = at the start), e.g. [15] or [1440, 30]. ' +
      'Replaces any existing alerts; [] removes them all.',
  );
const recurrenceRuleArg = z
  .string()
  .max(500)
  .describe(
    'iCalendar RRULE for a repeating event, e.g. FREQ=WEEKLY;BYDAY=MO or ' +
      'FREQ=MONTHLY;BYMONTHDAY=1;COUNT=6. DAILY, WEEKLY, MONTHLY or YEARLY.',
  );

const calendarLabel = (c: CalendarCollection) => ({ id: calendarIdOf(c.url), name: c.displayName });

/** The calendar's own zone when it's an IANA name; iCloud can hold Windows names like "Pacific Standard Time". */
const calendarZone = (c: CalendarCollection) =>
  c.timeZone !== null && isValidTimeZone(c.timeZone) ? c.timeZone : 'UTC';

const listedTimeZoneDescription =
  'The timeZone you listed events with, if any, so a floating event’s recurrenceId matches. ' +
  'Defaults to UTC.';

/** The calendar with this id, if the user can write events to it. */
async function writableCalendar(caldav: CalDavClient, calendarId: string) {
  const calendar = (await caldav.listCalendars()).find((c) => calendarIdOf(c.url) === calendarId);
  if (!calendar || !holdsEvents(calendar)) {
    throw new CalendarEditError(
      `No calendar with id ${calendarId}. Use calendar_list_calendars to find the id.`,
    );
  }
  if (calendar.subscription) {
    throw new CalendarEditError(
      `${calendar.displayName ?? calendarId} is a subscribed calendar, which is read-only here. ` +
        'Change it in the calendar it comes from.',
    );
  }
  if (calendar.readOnly) {
    throw new CalendarEditError(
      `${calendar.displayName ?? calendarId} is read-only for you, so its events can’t be changed.`,
    );
  }
  return calendar;
}

interface LoadedEvent {
  calendar: CalendarCollection;
  url: string;
  ics: string;
  etag: string;
  detail: EventDetail;
  source: EventSource;
  format: FormatOptions;
}

/** An event (or one occurrence) in a writable calendar, with the ETag to write against. */
async function loadEvent(
  caldav: CalDavClient,
  eventId: string,
  recurrenceId: string | undefined,
  floatingZone: string,
): Promise<LoadedEvent> {
  const { calendarId, url } = eventUrl(await caldav.calendarHome(), eventId);
  const calendar = await writableCalendar(caldav, calendarId);
  const object = await caldav.getObject(url);
  if (!object)
    throw new CalendarEditError(
      `No event with id ${eventId}. Use calendar_list_events or calendar_search_events to find ids.`,
    );
  if (object.etag === null) {
    throw new CalendarEditError(
      'iCloud did not return a version for this event, so it can’t be changed safely',
    );
  }
  const source = { id: eventId, calendarId, calendarName: calendar.displayName };
  const format = { rangeTimeZone: floatingZone };
  const detail = findEvent(object.data, source, recurrenceId, format);
  if (!detail) {
    throw new CalendarEditError(
      recurrenceId === undefined
        ? `Event ${eventId} has no readable VEVENT`
        : `Event ${eventId} has no occurrence ${recurrenceId}`,
    );
  }
  return { calendar, url, ics: object.data, etag: object.etag, detail, source, format };
}

const lower = (email: string | null) => email?.trim().toLowerCase() ?? '';

/** Who sent an event (or one occurrence of it) and who it went to. */
interface Invitation {
  organizer: string | null;
  attendees: string[];
}

const invitationOf = (detail: EventDetail): Invitation => ({
  organizer: detail.organizer?.email ?? detail.organizer?.name ?? null,
  attendees: detail.attendees.map((a) => lower(a.email)),
});

/**
 * Every invitation a change to `load` touches: the event's own and, for a whole series, those of
 * the occurrences changed on their own, which can have guests the series doesn't.
 */
function invitationsIn(load: LoadedEvent, recurrenceId: string | undefined): Invitation[] {
  const own = invitationOf(load.detail);
  if (recurrenceId !== undefined) return [own];
  const overrides = (parseCalendarObject(load.ics)?.getAllSubcomponents('vevent') ?? [])
    .filter((vevent) => vevent.hasProperty('recurrence-id'))
    .map((vevent): Invitation => {
      const sender = vevent.getFirstProperty('organizer');
      const person = sender ? personFrom(sender.getFirstValue(), sender.getParameter('cn')) : null;
      return {
        organizer: person?.email ?? person?.name ?? own.organizer,
        attendees: vevent
          .getAllProperties('attendee')
          .map((a) => lower(personFrom(a.getFirstValue(), a.getParameter('cn')).email)),
      };
    })
    // Without an organizer anywhere it's nobody's invitation, and iCloud emails nobody.
    .filter((invitation) => invitation.organizer !== null);
  return [own, ...overrides];
}

/**
 * Who the event belongs to. `own`: no attendees. `organizer`: the user sent it, and iCloud
 * emails the other attendees about changes. `invited`: someone else's invitation.
 */
async function roleOf(caldav: CalDavClient, touched: Invitation[], myEmails: string[] = []) {
  const invitations = touched.filter((i) => i.attendees.length > 0);
  if (invitations.length === 0) return { kind: 'own' as const, me: new Set<string>() };
  const me = await ownerEmails(caldav, myEmails);
  const others = invitations.find((i) => !me.has(lower(i.organizer)));
  if (others) return { kind: 'invited' as const, me, from: others.organizer };
  const notifies = [
    ...new Set(invitations.flatMap((i) => i.attendees).filter((e) => e !== '' && !me.has(e))),
  ];
  return { kind: 'organizer' as const, me, notifies };
}

const scopeOf = (detail: EventDetail, recurrenceId: string | undefined) =>
  recurrenceId !== undefined ? 'occurrence' : detail.recurring ? 'series' : 'event';

const notifiesJson = (notifies: string[]) =>
  notifies.length > 0
    ? {
        notifies: {
          attendees: notifies,
          note: 'You organized this event, so iCloud emails these attendees about the change.',
        },
      }
    : {};

function invitationRefusal(from: string | null, what: string) {
  return new CalendarEditError(
    `This is an invitation from ${from ?? 'someone else'}, so only they can ${what} it. Use ` +
      'calendar_respond_to_invitation to accept, decline or reply maybe. If that address is ' +
      'yours but not on your iCloud account, pass it in myEmails.',
  );
}

const organizerEmailsArg = z
  .array(z.email().max(254))
  .max(20)
  .optional()
  .describe(
    'Other addresses that are you, if you organized the event under one that isn’t on your ' +
      'iCloud account (e.g. a custom domain).',
  );

function viewAfter(load: LoadedEvent, ics: string, recurrenceId: string | undefined): EventView {
  const after = findEvent(ics, load.source, recurrenceId, load.format);
  if (!after) throw new CalendarEditError('The change would leave the event unreadable');
  return viewOf(after);
}

export function registerCalendarWriteTools(
  server: McpServer,
  context: ToolContext,
  deps: CalendarWriteDeps,
): void {
  const now = deps.now ?? (() => new Date());
  const newUid = deps.newUid ?? (() => randomUUID().toUpperCase());

  server.registerTool(
    'calendar_create_event',
    {
      title: 'Create event',
      description:
        'Create an event in one of your own iCloud calendars (not a subscribed or read-only ' +
        'one). Without attendees: nobody is invited or emailed. Called without confirmToken it ' +
        'only returns a preview of the event and a confirmToken; call again with the same ' +
        'arguments plus the token, once the user agrees, to create it. A date-only start ' +
        '(2026-12-03) makes an all-day event.',
      inputSchema: z.object({
        calendarId: z
          .string()
          .max(255)
          .describe('Calendar id from calendar_list_calendars, e.g. home.'),
        title: titleArg.describe('The event title.'),
        start: timeArg.describe(
          'Start: ISO 8601 date-time (2026-12-03T09:00, read in timeZone, or with Z or an ' +
            'offset), or a date (2026-12-03) for an all-day event.',
        ),
        end: timeArg
          .optional()
          .describe(
            'End, exclusive. Defaults to one hour after start, or the next day for all-day ' +
              'events (end is the day after the last day).',
          ),
        allDay: z
          .boolean()
          .optional()
          .describe('All-day event. Defaults to true when start is a date without a time.'),
        timeZone: timeZoneArg.describe(
          'IANA zone the event is in (e.g. Europe/London), and that times without an offset are ' +
            'read in. Defaults to the calendar’s zone, else UTC. Ignored for all-day events.',
        ),
        location: locationArg.optional().describe('Where it is.'),
        description: descriptionArg.optional().describe('Notes.'),
        availability: availabilityArg
          .optional()
          .describe('Show as busy or free. Defaults to busy, or free for all-day events.'),
        alarmMinutesBefore: alarmsArg.optional(),
        recurrenceRule: recurrenceRuleArg.optional(),
        confirmToken,
      }),
      annotations: WRITE,
    },
    ({ confirmToken: token, ...args }) =>
      run(context, 'calendar_create_event', async () => {
        const caldav = deps.client();
        let planned: { url: string; ics: string; id: string } | undefined;
        const result = await confirmWrite(context, {
          tool: 'calendar_create_event',
          args,
          confirmToken: token,
          preview: async () => {
            const calendar = await writableCalendar(caldav, args.calendarId);
            const uid = newUid();
            const resource = `${uid}.ics`;
            const ics = newEventIcs(args, {
              uid,
              now: now(),
              defaultZone: args.timeZone ?? calendarZone(calendar),
            });
            const id = `${args.calendarId}/${resource}`;
            const event = findEvent(
              ics,
              { id, calendarId: args.calendarId, calendarName: calendar.displayName },
              undefined,
              { rangeTimeZone: 'UTC' },
            );
            if (!event) throw new CalendarEditError('Could not build the event');
            planned = { url: new URL(encodeURIComponent(resource), calendar.url).href, ics, id };
            return { action: 'create', calendar: calendarLabel(calendar), event: viewOf(event) };
          },
          commit: async (preview) => {
            if (!planned) throw new CalendarEditError('Nothing to create');
            try {
              await caldav.putObject(planned.url, planned.ics, { create: true });
            } catch (error) {
              if (!(error instanceof UnconfirmedWriteError)) throw error;
              // A retry gets a new UID, so iCloud can't tell it's the same event.
              throw new UnconfirmedWriteError(
                `${error.message} If it was saved, its id is ${planned.id}, and creating it again ` +
                  'would add a second copy.',
                error.status,
              );
            }
            return { created: { id: planned.id, ...preview.event } };
          },
          audit: (preview, result) => ({
            calendarId: preview.calendar.id,
            title: preview.event.title,
            start: preview.event.start,
            eventId: result === undefined ? undefined : planned?.id,
          }),
        });
        return jsonResult(result);
      }),
  );

  server.registerTool(
    'calendar_update_event',
    {
      title: 'Update event',
      description:
        'Change an event in one of your own iCloud calendars: title, times, time zone, ' +
        'location, notes, busy/free, alerts or repeat rule. Only the fields you pass change; ' +
        'pass null to clear location, description or recurrenceRule. With recurrenceId only ' +
        'that occurrence changes; without it, the whole series. Invitations from other people ' +
        'can’t be changed (reply with calendar_respond_to_invitation). If you organized it with ' +
        'attendees, iCloud emails them the change; the preview lists them under notifies. ' +
        'Called without confirmToken it only returns a preview; call again with the same ' +
        'arguments plus the token, once the user agrees, to apply it.',
      inputSchema: z.object({
        eventId: eventIdArg,
        recurrenceId: recurrenceIdArg,
        title: titleArg.optional().describe('New title.'),
        start: timeArg
          .optional()
          .describe(
            'New start (ISO 8601 date-time, or a date for all-day). Without end, the event ' +
              'keeps its length.',
          ),
        end: timeArg.optional().describe('New end, exclusive. Without start, the start stays.'),
        allDay: z
          .boolean()
          .optional()
          .describe('Switch between all-day and timed; pass start (and end) with it.'),
        timeZone: timeZoneArg.describe(
          'IANA zone to move the event into, and that times without an offset are read in. ' +
            'Defaults to the event’s own zone. To match a recurrenceId, use listedTimeZone.',
        ),
        listedTimeZone: timeZoneArg.describe(
          `${listedTimeZoneDescription} Doesn’t move the event: use timeZone for that.`,
        ),
        location: locationArg.nullable().optional().describe('New location; null clears it.'),
        description: descriptionArg.nullable().optional().describe('New notes; null clears them.'),
        availability: availabilityArg.optional().describe('Show as busy or free.'),
        alarmMinutesBefore: alarmsArg.optional(),
        recurrenceRule: recurrenceRuleArg
          .nullable()
          .optional()
          .describe(
            'New repeat rule for the whole series (e.g. FREQ=WEEKLY;BYDAY=TU), or null to stop ' +
              'it repeating, which also drops its changed and cancelled occurrences.',
          ),
        myEmails: organizerEmailsArg,
        confirmToken,
      }),
      annotations: DESTRUCTIVE_WRITE,
    },
    ({ confirmToken: token, ...args }) =>
      run(context, 'calendar_update_event', async () => {
        const { eventId, recurrenceId, listedTimeZone, myEmails, ...rest } = args;
        const fields: EventFields = rest;
        if (Object.values(fields).every((v) => v === undefined)) {
          return errorResult('Nothing to change: pass at least one field to update.');
        }
        const caldav = deps.client();
        const floatingZone = listedTimeZone ?? 'UTC';
        let planned: { url: string; ics: string; etag: string } | undefined;
        const result = await confirmWrite(context, {
          tool: 'calendar_update_event',
          args,
          confirmToken: token,
          preview: async () => {
            const load = await loadEvent(caldav, eventId, recurrenceId, floatingZone);
            const role = await roleOf(caldav, invitationsIn(load, recurrenceId), myEmails);
            if (role.kind === 'invited') throw invitationRefusal(role.from, 'change');
            const { ics, keptOccurrences } = updatedEventIcs(load.ics, fields, {
              recurrenceId,
              floatingZone,
              defaultZone: calendarZone(load.calendar),
              current: load.detail,
              now: now(),
            });
            const before = viewOf(load.detail);
            const after = viewAfter(load, ics, recurrenceId);
            const changes = changesBetween(before, after);
            if (Object.keys(changes).length === 0) {
              throw new CalendarEditError('That would not change anything.');
            }
            planned = { url: load.url, ics, etag: load.etag };
            return {
              action: 'update',
              calendar: calendarLabel(load.calendar),
              eventId,
              recurrenceId: recurrenceId ?? null,
              scope: scopeOf(load.detail, recurrenceId),
              changes,
              event: after,
              ...(keptOccurrences.length > 0
                ? {
                    occurrencesKeepingTheirOwn: {
                      occurrences: keptOccurrences,
                      note:
                        'These occurrences were changed on their own before, so they keep their ' +
                        'own value for these fields.',
                    },
                  }
                : {}),
              ...notifiesJson(role.kind === 'organizer' ? role.notifies : []),
              version: load.etag,
            };
          },
          commit: async (preview) => {
            if (!planned) throw new CalendarEditError('Nothing to update');
            await caldav.putObject(planned.url, planned.ics, { etag: planned.etag });
            return {
              updated: { id: eventId, recurrenceId: recurrenceId ?? null, ...preview.event },
            };
          },
          // Which fields changed, never their values (notes can hold anything).
          audit: (preview) => ({
            eventId,
            recurrenceId: recurrenceId ?? null,
            title: preview.event.title,
            fields: Object.keys(preview.changes).join(','),
            notified: 'notifies' in preview ? (preview.notifies?.attendees.length ?? 0) : 0,
          }),
        });
        return jsonResult(result);
      }),
  );

  server.registerTool(
    'calendar_delete_event',
    {
      title: 'Delete event',
      description:
        'Delete an event from one of your own iCloud calendars. With recurrenceId only that ' +
        'occurrence is removed; without it, the whole series. Invitations from other people ' +
        'can’t be deleted here: decline them with calendar_respond_to_invitation. If you ' +
        'organized it with attendees, iCloud emails them a cancellation; the preview lists ' +
        'them under notifies. Called without confirmToken it only returns a preview; call again ' +
        'with the same arguments plus the token, once the user agrees, to delete it.',
      inputSchema: z.object({
        eventId: eventIdArg,
        recurrenceId: recurrenceIdArg,
        timeZone: timeZoneArg.describe(listedTimeZoneDescription),
        myEmails: organizerEmailsArg,
        confirmToken,
      }),
      annotations: DESTRUCTIVE_WRITE,
    },
    ({ confirmToken: token, ...args }) =>
      run(context, 'calendar_delete_event', async () => {
        const caldav = deps.client();
        const floatingZone = args.timeZone ?? 'UTC';
        let planned: { url: string; etag: string; ics: string | null } | undefined;
        const result = await confirmWrite(context, {
          tool: 'calendar_delete_event',
          args,
          confirmToken: token,
          preview: async () => {
            const load = await loadEvent(caldav, args.eventId, args.recurrenceId, floatingZone);
            const role = await roleOf(
              caldav,
              invitationsIn(load, args.recurrenceId),
              args.myEmails,
            );
            if (role.kind === 'invited') throw invitationRefusal(role.from, 'delete');
            const ics =
              args.recurrenceId === undefined
                ? null
                : withoutOccurrence(load.ics, args.recurrenceId, floatingZone, now());
            planned = { url: load.url, etag: load.etag, ics };
            return {
              action: 'delete',
              calendar: calendarLabel(load.calendar),
              eventId: args.eventId,
              recurrenceId: args.recurrenceId ?? null,
              scope: scopeOf(load.detail, args.recurrenceId),
              event: viewOf(load.detail),
              ...notifiesJson(role.kind === 'organizer' ? role.notifies : []),
              version: load.etag,
            };
          },
          commit: async (preview) => {
            if (!planned) throw new CalendarEditError('Nothing to delete');
            if (planned.ics === null) await caldav.deleteObject(planned.url, planned.etag);
            else await caldav.putObject(planned.url, planned.ics, { etag: planned.etag });
            return {
              deleted: {
                id: args.eventId,
                recurrenceId: args.recurrenceId ?? null,
                scope: preview.scope,
                title: preview.event.title,
              },
            };
          },
          audit: (preview) => ({
            eventId: args.eventId,
            recurrenceId: args.recurrenceId ?? null,
            scope: preview.scope,
            title: preview.event.title,
            notified: 'notifies' in preview ? (preview.notifies?.attendees.length ?? 0) : 0,
          }),
        });
        return jsonResult(result);
      }),
  );

  server.registerTool(
    'calendar_respond_to_invitation',
    {
      title: 'Reply to invitation',
      description:
        'Accept, decline or reply maybe (tentative) to an invitation in your iCloud calendar. ' +
        'iCloud sends your reply to the organizer. With recurrenceId only that occurrence; ' +
        'without it, the whole series. Called without confirmToken it only returns a preview; ' +
        'call again with the same arguments plus the token, once the user agrees, to reply. ' +
        'Invitations in subscribed calendars (e.g. a work Google Calendar) can’t be answered ' +
        'here: reply in that calendar.',
      inputSchema: z.object({
        eventId: eventIdArg,
        recurrenceId: recurrenceIdArg,
        response: z
          .enum(['accepted', 'tentative', 'declined'])
          .describe('Your reply: accepted, tentative (maybe) or declined.'),
        myEmails: z
          .array(z.email().max(254))
          .max(20)
          .optional()
          .describe(
            'Other addresses that are you, if you were invited under one that isn’t on your ' +
              'iCloud account.',
          ),
        timeZone: timeZoneArg.describe(listedTimeZoneDescription),
        confirmToken,
      }),
      annotations: WRITE,
    },
    ({ confirmToken: token, ...args }) =>
      run(context, 'calendar_respond_to_invitation', async () => {
        const caldav = deps.client();
        const floatingZone = args.timeZone ?? 'UTC';
        const reply: Reply = args.response;
        let planned: { url: string; ics: string; etag: string } | undefined;
        const result = await confirmWrite(context, {
          tool: 'calendar_respond_to_invitation',
          args,
          confirmToken: token,
          preview: async () => {
            const load = await loadEvent(caldav, args.eventId, args.recurrenceId, floatingZone);
            const role = await roleOf(caldav, [invitationOf(load.detail)], args.myEmails);
            if (role.kind === 'own') {
              throw new CalendarEditError(
                'This event has no attendees, so there is nothing to reply to.',
              );
            }
            if (role.kind === 'organizer') {
              throw new CalendarEditError(
                'You organized this event, so there is nothing to reply to.',
              );
            }
            const mine = load.detail.attendees.find((a) => role.me.has(lower(a.email)));
            const current = mine ? (mine.status ?? 'needs-action') : null;
            if (current === reply) {
              throw new CalendarEditError(`Your reply is already ${reply}.`);
            }
            const ics = repliedIcs(load.ics, reply, {
              recurrenceId: args.recurrenceId,
              floatingZone,
              me: role.me,
            });
            planned = { url: load.url, ics, etag: load.etag };
            return {
              action: 'reply',
              calendar: calendarLabel(load.calendar),
              eventId: args.eventId,
              recurrenceId: args.recurrenceId ?? null,
              scope: scopeOf(load.detail, args.recurrenceId),
              event: {
                title: load.detail.title,
                start: load.detail.start,
                end: load.detail.end,
                organizer: load.detail.organizer,
              },
              from: current,
              to: reply,
              note: 'iCloud sends your reply to the organizer.',
              version: load.etag,
            };
          },
          commit: async (preview) => {
            if (!planned) throw new CalendarEditError('Nothing to reply to');
            await caldav.putObject(planned.url, planned.ics, { etag: planned.etag });
            return {
              replied: {
                id: args.eventId,
                recurrenceId: args.recurrenceId ?? null,
                response: reply,
                title: preview.event.title,
              },
            };
          },
          audit: (preview) => ({
            eventId: args.eventId,
            recurrenceId: args.recurrenceId ?? null,
            scope: preview.scope,
            title: preview.event.title,
            response: preview.to,
          }),
        });
        return jsonResult(result);
      }),
  );
}
