import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';
import {
  calendarsWithSubscriptionResponse,
  fakeICloud,
  HOME,
  multistatus,
  xmlResponse,
  type FakeRequest,
  type Route,
} from './fakeICloud.js';
import { orphanOccurrence, singleEvent, weeklyEvent } from './fixtures.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const APPLE_ID = 'me@icloud.com';
const UID = 'NEW-EVENT-UID';

const ics = (...lines: string[]) =>
  ['BEGIN:VCALENDAR', 'VERSION:2.0', ...lines, 'END:VCALENDAR'].join('\r\n');

/** A one-off event of the user's own, no attendees. */
const dentist = ics(
  'BEGIN:VEVENT',
  'UID:dentist-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART;TZID=Europe/London:20261210T090000',
  'DTEND;TZID=Europe/London:20261210T093000',
  'SUMMARY:Dentist',
  'LOCATION:High Street',
  'X-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-TITLE=High Street:geo:51.5,-0.1',
  'END:VEVENT',
);

/** An invitation from someone else to the user (owner@example.com). */
const invitation = ics(
  'BEGIN:VEVENT',
  'UID:invite-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART:20261211T150000Z',
  'DTEND:20261211T160000Z',
  'SUMMARY:Budget review',
  'ORGANIZER;CN=Boss:mailto:boss@example.com',
  'ATTENDEE;CN=Boss;PARTSTAT=ACCEPTED:mailto:boss@example.com',
  'ATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:owner@example.com',
  'END:VEVENT',
);

/** A weekly invitation, to reply to one occurrence. */
const weeklyInvitation = ics(
  'BEGIN:VEVENT',
  'UID:weekly-invite-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART:20261207T100000Z',
  'DTEND:20261207T103000Z',
  'RRULE:FREQ=WEEKLY;COUNT=4',
  'SUMMARY:Team sync',
  'ORGANIZER:mailto:boss@example.com',
  'ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@example.com',
  'END:VEVENT',
);

/** A floating weekly series (no zone), Mondays 09:00 to 10:00. */
const floatingWeekly = ics(
  'BEGIN:VEVENT',
  'UID:floating-weekly-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART:20261207T090000',
  'DTEND:20261207T100000',
  'RRULE:FREQ=WEEKLY;COUNT=4',
  'SUMMARY:Piano',
  'END:VEVENT',
);

/** A floating one-off event. */
const floatingOnce = ics(
  'BEGIN:VEVENT',
  'UID:floating-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART:20261210T090000',
  'DTEND:20261210T100000',
  'SUMMARY:Haircut',
  'END:VEVENT',
);

/** A timed weekly series that ends on a date (UNTIL in UTC). */
const untilWeekly = ics(
  'BEGIN:VEVENT',
  'UID:until-weekly-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART;TZID=America/New_York:20261207T090000',
  'DTEND;TZID=America/New_York:20261207T100000',
  'RRULE:FREQ=WEEKLY;UNTIL=20261229T035959Z',
  'SUMMARY:Gym',
  'END:VEVENT',
);

/** An all-day weekly series that ends on a date. */
const untilAllDay = ics(
  'BEGIN:VEVENT',
  'UID:until-allday-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART;VALUE=DATE:20261207',
  'DTEND;VALUE=DATE:20261208',
  'RRULE:FREQ=WEEKLY;UNTIL=20261228',
  'SUMMARY:Bins',
  'END:VEVENT',
);

/** An event the user organized, with a guest. */
const hosted = ics(
  'BEGIN:VEVENT',
  'UID:hosted-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART:20261212T120000Z',
  'DTEND:20261212T130000Z',
  'SUMMARY:Lunch',
  'ORGANIZER:mailto:owner@example.com',
  'ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@example.com',
  'ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:guest@example.com',
  'END:VEVENT',
);

/** An event in a zone named only by its own VTIMEZONE, as Outlook writes them. */
const tokyoWindows = ics(
  'BEGIN:VTIMEZONE',
  'TZID:Tokyo Standard Time',
  'BEGIN:STANDARD',
  'DTSTART:16010101T000000',
  'TZOFFSETFROM:+0900',
  'TZOFFSETTO:+0900',
  'END:STANDARD',
  'END:VTIMEZONE',
  'BEGIN:VEVENT',
  'UID:tokyo-1',
  'DTSTAMP:20261101T000000Z',
  'DTSTART;TZID=Tokyo Standard Time:20261210T090000',
  'DTEND;TZID=Tokyo Standard Time:20261210T100000',
  'SUMMARY:Call Tokyo',
  'END:VEVENT',
);

/** An event the user organized under an address that isn't on their iCloud account. */
const hostedAlias = hosted
  .replace('UID:hosted-1', 'UID:hosted-alias-1')
  .replaceAll('mailto:owner@example.com', 'mailto:me@custom.example');

/** A weekly series the user organized, where one occurrence (14 December) has an extra guest. */
const hostedWeekly = (seriesGuests: string[], occurrenceOrganizer = 'owner@example.com') =>
  ics(
    'BEGIN:VEVENT',
    'UID:hosted-weekly-1',
    'DTSTAMP:20261101T000000Z',
    'DTSTART:20261207T100000Z',
    'DTEND:20261207T103000Z',
    'RRULE:FREQ=WEEKLY;COUNT=4',
    'SUMMARY:Planning',
    ...(seriesGuests.length > 0 ? ['ORGANIZER:mailto:owner@example.com'] : []),
    ...seriesGuests.map((guest) => `ATTENDEE:mailto:${guest}`),
    'END:VEVENT',
    'BEGIN:VEVENT',
    'UID:hosted-weekly-1',
    'DTSTAMP:20261101T000000Z',
    'RECURRENCE-ID:20261214T100000Z',
    'DTSTART:20261214T100000Z',
    'DTEND:20261214T103000Z',
    'SUMMARY:Planning',
    `ORGANIZER:mailto:${occurrenceOrganizer}`,
    ...seriesGuests.map((guest) => `ATTENDEE:mailto:${guest}`),
    'ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@example.com',
    'ATTENDEE:mailto:Extra@example.com',
    'END:VEVENT',
  );

/** iCloud applies the write, then the connection dies the way `kind` says. */
const dropsAnswer =
  (inner: Route, kind: 'timeout' | 'reset' | '504' | 'body'): Route =>
  (req) => {
    const response = inner(req);
    if (req.method !== 'PUT' && req.method !== 'DELETE') return response;
    if (kind === '504') return new Response('', { status: 504 });
    if (kind === 'body') {
      const broken = new ReadableStream({
        pull(controller) {
          controller.error(new Error('socket closed'));
        },
      });
      return new Response(broken, { status: 201 });
    }
    throw kind === 'timeout'
      ? new DOMException('The operation timed out', 'TimeoutError')
      : new TypeError('fetch failed');
  };

const escape = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');

/** A tiny stateful CalDAV store: multiget, conditional PUT and DELETE, ETags that change. */
function store(initial: Record<string, string>, options: { calendarZone?: string } = {}) {
  const objects = new Map<string, { data: string; etag: string }>();
  let version = 1;
  for (const [path, data] of Object.entries(initial)) {
    objects.set(`/123456/calendars/${path}`, { data, etag: `"v${version++}"` });
  }
  const writes: FakeRequest[] = [];
  const route: Route = (req) => {
    const path = new URL(req.url).pathname;
    if (req.method === 'PROPFIND' && req.url === HOME) {
      const calendars = calendarsWithSubscriptionResponse();
      return xmlResponse(
        options.calendarZone === undefined
          ? calendars
          : calendars.replace('TZID:Europe/London', `TZID:${options.calendarZone}`),
      );
    }
    if (req.method === 'PROPFIND' && req.body.includes('calendar-user-address-set')) {
      return xmlResponse(
        multistatus(
          `<response><href>/123456/principal/</href><propstat><prop><cal:calendar-user-address-set><href>mailto:owner@example.com</href></cal:calendar-user-address-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
        ),
      );
    }
    if (req.method === 'REPORT' && req.body.includes('calendar-multiget')) {
      const found = [...objects].filter(([p]) => req.body.includes(`<d:href>${p}</d:href>`));
      return xmlResponse(
        multistatus(
          found
            .map(
              ([p, o]) =>
                `<response><href>${p}</href><propstat><prop><getetag>${o.etag}</getetag><cal:calendar-data>${escape(o.data)}</cal:calendar-data></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
            )
            .join(''),
        ),
      );
    }
    if (req.method === 'PUT' || req.method === 'DELETE') {
      writes.push(req);
      const existing = objects.get(path);
      if (req.headers['if-none-match'] === '*' && existing)
        return new Response('', { status: 412 });
      const ifMatch = req.headers['if-match'];
      if (ifMatch !== undefined && existing?.etag !== ifMatch) {
        return new Response('', { status: 412 });
      }
      if (req.method === 'DELETE') {
        objects.delete(path);
        return new Response(null, { status: 204 });
      }
      const etag = `"v${version++}"`;
      objects.set(path, { data: req.body, etag });
      return new Response(null, { status: existing ? 204 : 201, headers: { ETag: etag } });
    }
    return undefined;
  };
  return { objects, writes, route };
}

async function connect(
  routes: Route[],
  options: { confirmer?: WriteConfirmer; appleId?: string } = {},
) {
  const { fetch, requests } = fakeICloud(routes);
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const appleId = options.appleId ?? APPLE_ID;
  const server = createMcpServer(
    {
      credentials: new AppleCredentials(appleId, PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: (options.confirmer ?? new WriteConfirmer()).forAccount(appleId),
    },
    [
      createCalendarTools({
        fetch,
        now: () => new Date('2026-12-03T12:00:00Z'),
        newUid: () => UID,
      }),
    ],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) => {
    const result = (await client.callTool({ name, arguments: args })) as {
      isError?: boolean;
      // Results are checked with matchers; reaching into them untyped keeps the tests readable.
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      structuredContent?: Record<string, any>;
      content: { type: string; text: string }[];
    };
    return result;
  };
  /** Preview, then commit with the token. */
  const confirm = async (name: string, args: Record<string, unknown>) => {
    const preview = await call(name, args);
    expect(preview.isError, preview.content[0]?.text).toBeFalsy();
    expect(preview.structuredContent?.status).toBe('preview');
    const done = await call(name, {
      ...args,
      confirmToken: preview.structuredContent?.confirmToken as string,
    });
    return { preview, done };
  };
  return { client, call, confirm, requests, lines, reportAuthFailure };
}

const errorText = (r: { content: { text: string }[] }) => r.content[0]?.text ?? '';

describe('calendar write tools', () => {
  it('annotates writes, and only deletes and updates as destructive', async () => {
    const { client } = await connect([]);
    const { tools } = await client.listTools();
    const byName = new Map(tools.map((t) => [t.name, t]));
    for (const [name, destructive] of [
      ['calendar_create_event', false],
      ['calendar_update_event', true],
      ['calendar_delete_event', true],
      ['calendar_respond_to_invitation', false],
    ] as const) {
      const tool = byName.get(name);
      expect(tool?.annotations).toMatchObject({
        readOnlyHint: false,
        destructiveHint: destructive,
      });
      expect(tool?.inputSchema.properties).toHaveProperty('confirmToken');
    }
  });

  describe('calendar_create_event', () => {
    const args = {
      calendarId: 'home',
      title: 'Haircut',
      start: '2026-12-10T09:00',
      end: '2026-12-10T09:45',
      location: 'Salon',
      alarmMinutesBefore: [30],
    };

    it('previews without writing, then creates once with the token', async () => {
      const s = store({});
      const { call, confirm, requests } = await connect([s.route]);

      const { preview, done } = await confirm('calendar_create_event', args);
      expect(preview.structuredContent?.preview).toEqual({
        action: 'create',
        calendar: { id: 'home', name: 'Home' },
        event: {
          title: 'Haircut',
          start: '2026-12-10T09:00:00+00:00',
          end: '2026-12-10T09:45:00+00:00',
          allDay: false,
          timeZone: 'Europe/London',
          location: 'Salon',
          description: null,
          availability: 'busy',
          alarms: [{ action: 'display', minutesBefore: 30, relativeTo: 'start', at: null }],
          recurrenceRule: null,
        },
      });
      // The preview wrote nothing; only the commit did.
      expect(s.writes).toHaveLength(1);
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        created: { id: `home/${UID}.ics`, title: 'Haircut' },
      });

      const put = s.writes[0]!;
      expect(put.method).toBe('PUT');
      expect(put.url).toBe(`${HOME}home/${UID}.ics`);
      expect(put.headers['if-none-match']).toBe('*');
      expect(put.headers['content-type']).toMatch(/^text\/calendar/);
      expect(put.body).toContain('DTSTART;TZID=Europe/London:20261210T090000');
      expect(put.body).toContain('BEGIN:VTIMEZONE\r\nTZID:Europe/London');
      expect(put.body).toContain(`UID:${UID}`);
      expect(put.body).toContain('TRIGGER:-PT30M');
      expect(requests.filter((r) => r.method === 'PUT')).toHaveLength(1);

      // It reads back through the read tools.
      const read = await call('calendar_get_event', { eventId: `home/${UID}.ics` });
      expect(read.structuredContent?.event).toMatchObject({
        title: 'Haircut',
        start: '2026-12-10T09:00:00+00:00',
        location: 'Salon',
      });

      // The token works once.
      const again = await call('calendar_create_event', {
        ...args,
        confirmToken: preview.structuredContent?.confirmToken as string,
      });
      expect(again.isError).toBe(true);
      expect(errorText(again)).toMatch(/already been used/);
      expect(s.writes).toHaveLength(1);
    });

    it('makes a date-only start an all-day event shown as free', async () => {
      const s = store({});
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_create_event', {
        calendarId: 'home',
        title: 'Holiday',
        start: '2026-12-24',
        end: '2026-12-27',
      });
      expect(preview.structuredContent?.preview.event).toMatchObject({
        start: '2026-12-24',
        end: '2026-12-27',
        allDay: true,
        availability: 'free',
      });
      expect(s.writes[0]?.body).toContain('DTSTART;VALUE=DATE:20261224');
      expect(s.writes[0]?.body).toContain('TRANSP:TRANSPARENT');
      expect(s.writes[0]?.body).not.toContain('VTIMEZONE');
    });

    it('creates a repeating event in the given zone', async () => {
      const s = store({});
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_create_event', {
        calendarId: 'home',
        title: 'Piano',
        start: '2026-12-07T17:00',
        timeZone: 'America/New_York',
        recurrenceRule: 'FREQ=WEEKLY;BYDAY=MO',
      });
      expect(preview.structuredContent?.preview.event).toMatchObject({
        start: '2026-12-07T17:00:00-05:00',
        end: '2026-12-07T18:00:00-05:00',
        timeZone: 'America/New_York',
        recurrenceRule: 'FREQ=WEEKLY;BYDAY=MO',
      });
      expect(s.writes[0]?.body).toContain('RRULE:FREQ=WEEKLY;BYDAY=MO');
      expect(s.writes[0]?.body).toContain('RRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU');
    });

    it.each([
      [{ calendarId: 'sub-1234' }, /subscribed calendar/],
      [{ calendarId: 'ABC-DEF' }, /read-only/],
      [{ calendarId: 'nope' }, /No calendar with id nope/],
      [{ recurrenceRule: 'FREQ=MINUTELY' }, /DAILY, WEEKLY, MONTHLY or YEARLY/],
      [{ recurrenceRule: 'FREQ=DAILY\r\nATTENDEE:mailto:x@example.com' }, /RRULE/],
      [{ end: '2026-12-10T08:00' }, /end must be after start/],
      [{ start: 'tomorrow' }, /ISO 8601/],
      [{ allDay: true }, /All-day events take dates/],
    ])('refuses %j', async (overrides, message) => {
      const s = store({});
      const { call, requests } = await connect([s.route]);
      const result = await call('calendar_create_event', { ...args, ...overrides });
      expect(result.isError).toBe(true);
      expect(errorText(result)).toMatch(message);
      expect(requests.some((r) => r.method === 'PUT' || r.method === 'DELETE')).toBe(false);
    });

    it('falls back to UTC when the calendar’s zone is not an IANA name', async () => {
      const s = store({}, { calendarZone: 'Pacific Standard Time' });
      const { confirm } = await connect([s.route]);
      const { done } = await confirm('calendar_create_event', {
        calendarId: 'home',
        title: 'Call',
        start: '2026-12-10T09:00',
      });
      expect(done.isError, errorText(done)).toBeFalsy();
      expect(s.writes[0]!.body).toContain('DTSTART:20261210T090000Z');
    });

    it('says the event already exists when the create precondition fails', async () => {
      const s = store({ [`home/${UID}.ics`]: dentist });
      const { confirm } = await connect([s.route]);
      const { done } = await confirm('calendar_create_event', {
        calendarId: 'home',
        title: 'Call',
        start: '2026-12-10T09:00',
      });
      expect(done.isError).toBe(true);
      expect(errorText(done)).toMatch(/already exists/);
    });

    it.each(['timeout', 'reset', '504'] as const)(
      'says the event may have been saved when iCloud never confirms it (%s)',
      async (kind) => {
        const s = store({});
        const { confirm, call, lines } = await connect([dropsAnswer(s.route, kind)]);
        const { done } = await confirm('calendar_create_event', args);
        expect(done.isError).toBe(true);
        expect(errorText(done)).toMatch(/may or may not have been saved/);
        expect(errorText(done)).toMatch(/second copy/);
        expect(errorText(done)).toContain(`home/${UID}.ics`);
        expect(lines.join('\n')).not.toContain(PASSWORD);
        // The id it names finds the event, which did land.
        const read = await call('calendar_get_event', { eventId: `home/${UID}.ics` });
        expect(read.structuredContent?.event).toMatchObject({ title: 'Haircut' });
      },
    );

    it('counts the event as saved when only the body of the answer is lost', async () => {
      const s = store({});
      const { confirm } = await connect([dropsAnswer(s.route, 'body')]);
      const { done } = await confirm('calendar_create_event', args);
      expect(done.structuredContent).toMatchObject({ status: 'done' });
    });

    it('refuses to follow a redirect for a write', async () => {
      const s = store({});
      const moved: Route = (req) =>
        req.method === 'PUT' && !req.url.includes('elsewhere')
          ? new Response(null, {
              status: 308,
              headers: { Location: `${HOME}other/elsewhere.ics` },
            })
          : undefined;
      const { confirm } = await connect([moved, s.route]);
      const { done } = await confirm('calendar_create_event', {
        calendarId: 'home',
        title: 'Call',
        start: '2026-12-10T09:00',
      });
      expect(done.isError).toBe(true);
      expect(s.writes).toEqual([]);
    });

    it('never leaks the subscribed feed address', async () => {
      const { call, lines } = await connect([store({}).route]);
      const result = await call('calendar_create_event', { ...args, calendarId: 'sub-1234' });
      const everything = JSON.stringify(result) + lines.join('\n');
      expect(everything).not.toContain('s3cr3t');
    });
  });

  describe('confirm tokens', () => {
    const args = { calendarId: 'home', title: 'Haircut', start: '2026-12-10T09:00' };

    it('returns a new preview instead of writing when the arguments changed', async () => {
      const s = store({});
      const { call } = await connect([s.route]);
      const preview = await call('calendar_create_event', args);
      const token = preview.structuredContent?.confirmToken as string;
      const changed = await call('calendar_create_event', {
        ...args,
        title: 'Something else',
        confirmToken: token,
      });
      expect(changed.structuredContent?.status).toBe('changed');
      expect(s.writes).toHaveLength(0);
    });

    it('refuses a token from another tool or another Apple ID', async () => {
      const confirmer = new WriteConfirmer();
      const s = store({ 'home/dentist.ics': dentist });
      const mine = await connect([s.route], { confirmer });
      const preview = await mine.call('calendar_create_event', args);
      const token = preview.structuredContent?.confirmToken as string;

      const otherTool = await mine.call('calendar_delete_event', {
        eventId: 'home/dentist.ics',
        confirmToken: token,
      });
      expect(errorText(otherTool)).toMatch(/not valid for this action or account/);

      const someoneElse = await connect([s.route], { confirmer, appleId: 'other@icloud.com' });
      const theirs = await someoneElse.call('calendar_create_event', {
        ...args,
        confirmToken: token,
      });
      expect(errorText(theirs)).toMatch(/not valid for this action or account/);
      expect(s.writes).toHaveLength(0);
    });
  });

  describe('calendar_update_event', () => {
    it('changes only the fields passed, conditional on the ETag', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const { confirm } = await connect([s.route]);
      const { preview, done } = await confirm('calendar_update_event', {
        eventId: 'home/dentist.ics',
        start: '2026-12-10T14:00',
        location: 'Market Street',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        action: 'update',
        scope: 'event',
        recurrenceId: null,
        changes: {
          start: { from: '2026-12-10T09:00:00+00:00', to: '2026-12-10T14:00:00+00:00' },
          end: { from: '2026-12-10T09:30:00+00:00', to: '2026-12-10T14:30:00+00:00' },
          location: { from: 'High Street', to: 'Market Street' },
        },
        version: '"v1"',
      });
      expect(preview.structuredContent?.preview).not.toHaveProperty('notifies');
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        updated: { title: 'Dentist' },
      });
      const put = s.writes[0]!;
      expect(put.headers['if-match']).toBe('"v1"');
      expect(put.body).toContain('DTSTART;TZID=Europe/London:20261210T140000');
      expect(put.body).toContain('LOCATION:Market Street');
      expect(put.body).toContain('SEQUENCE:1');
      expect(put.body).not.toContain('X-APPLE-STRUCTURED-LOCATION');
    });

    it('clears fields passed as null', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/dentist.ics',
        location: null,
      });
      expect(preview.structuredContent?.preview.changes).toEqual({
        location: { from: 'High Street', to: null },
      });
      expect(s.writes[0]?.body).not.toContain('LOCATION');
    });

    it('changes one occurrence of a series through an override', async () => {
      const s = store({ 'home/weekly.ics': weeklyEvent });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/weekly.ics',
        recurrenceId: '2026-11-30T09:30:00Z',
        title: 'Standup (demo day)',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        scope: 'occurrence',
        changes: { title: { from: 'Standup', to: 'Standup (demo day)' } },
      });
      const body = s.writes[0]!.body;
      expect(body).toContain('RECURRENCE-ID;TZID=Europe/London:20261130T093000');
      expect(body).toContain('SUMMARY:Standup (demo day)');
      // The series keeps its title.
      expect(body).toMatch(/SUMMARY:Standup\r\n/);
    });

    it('moves a series with its cancelled and moved occurrences', async () => {
      const s = store({ 'home/weekly.ics': weeklyEvent });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/weekly.ics',
        start: '2026-11-02T10:30',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        scope: 'series',
        changes: {
          start: { from: '2026-11-02T09:30:00+00:00', to: '2026-11-02T10:30:00+00:00' },
        },
      });
      const body = s.writes[0]!.body;
      expect(body).toContain('EXDATE;TZID=Europe/London:20261116T103000');
      expect(body).toContain('RECURRENCE-ID;TZID=Europe/London:20261123T103000');
      // The moved occurrence keeps its own time.
      expect(body).toContain('DTSTART;TZID=Europe/London:20261123T110000');
    });

    it('keeps the start of a floating event when only the end changes', async () => {
      const s = store({ 'home/haircut.ics': floatingOnce }, { calendarZone: 'America/New_York' });
      const { confirm } = await connect([s.route]);
      const { done } = await confirm('calendar_update_event', {
        eventId: 'home/haircut.ics',
        end: '2026-12-10T11:00',
      });
      expect(done.isError, errorText(done)).toBeFalsy();
      const body = s.writes[0]!.body;
      expect(body).toContain('DTSTART;TZID=America/New_York:20261210T090000');
      expect(body).toContain('DTEND;TZID=America/New_York:20261210T110000');
    });

    it('matches a floating occurrence by listedTimeZone without moving it', async () => {
      const s = store({ 'home/piano.ics': floatingWeekly });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/piano.ics',
        // 09:00 floating, listed in New York.
        recurrenceId: '2026-12-14T14:00:00Z',
        listedTimeZone: 'America/New_York',
        title: 'Piano recital',
      });
      expect(preview.structuredContent?.preview.changes).toEqual({
        title: { from: 'Piano', to: 'Piano recital' },
      });
      const body = s.writes[0]!.body;
      expect(body).toContain('RECURRENCE-ID:20261214T090000\r\n');
      expect(body).toContain('DTSTART:20261214T090000\r\n');
      expect(body).not.toContain('America/New_York');
    });

    it('carries a series change to moved occurrences that had the old value', async () => {
      const s = store({ 'home/weekly.ics': weeklyEvent });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/weekly.ics',
        title: 'Daily standup',
        location: 'Room B',
      });
      // The moved occurrence had its own title, so it keeps it, and the preview says so.
      expect(preview.structuredContent?.preview.occurrencesKeepingTheirOwn.occurrences).toEqual([
        { recurrenceId: '2026-11-23T09:30:00Z', keeps: ['title'] },
      ]);
      const body = s.writes[0]!.body;
      expect(body.match(/LOCATION:Room B/g)).toHaveLength(2);
      expect(body).toContain('SUMMARY:Standup (moved)');
      expect(body.match(/SUMMARY:Daily standup/g)).toHaveLength(1);
    });

    it('converts UNTIL when a series becomes all-day', async () => {
      const s = store({ 'home/gym.ics': untilWeekly });
      const { confirm } = await connect([s.route]);
      const { done } = await confirm('calendar_update_event', {
        eventId: 'home/gym.ics',
        allDay: true,
        start: '2026-12-07',
      });
      expect(done.isError, errorText(done)).toBeFalsy();
      const body = s.writes[0]!.body;
      expect(body).toContain('DTSTART;VALUE=DATE:20261207');
      // 2026-12-29T03:59:59Z is still the 28th in New York.
      expect(body).toMatch(/RRULE:FREQ=WEEKLY;UNTIL=20261228\r\n/);
    });

    it('converts UNTIL when an all-day series gets times', async () => {
      const s = store({ 'home/bins.ics': untilAllDay });
      const { confirm } = await connect([s.route]);
      const { done } = await confirm('calendar_update_event', {
        eventId: 'home/bins.ics',
        allDay: false,
        start: '2026-12-07T07:00',
        timeZone: 'America/New_York',
      });
      expect(done.isError, errorText(done)).toBeFalsy();
      // The end of the 28th in New York, in UTC.
      expect(s.writes[0]!.body).toMatch(/RRULE:FREQ=WEEKLY;UNTIL=20261229T045959Z\r\n/);
    });

    it('returns a new preview if the event changed since the preview', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const { call } = await connect([s.route]);
      const preview = await call('calendar_update_event', {
        eventId: 'home/dentist.ics',
        title: 'Dentist (check-up)',
      });
      // Someone edits it on their phone meanwhile.
      s.objects.set('/123456/calendars/home/dentist.ics', {
        data: dentist.replace('High Street', 'Elm Road'),
        etag: '"phone"',
      });
      const result = await call('calendar_update_event', {
        eventId: 'home/dentist.ics',
        title: 'Dentist (check-up)',
        confirmToken: preview.structuredContent?.confirmToken as string,
      });
      expect(result.structuredContent?.status).toBe('changed');
      expect(s.writes).toHaveLength(0);
    });

    it('reports a conflict iCloud catches at write time', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const conflict: Route = (req) =>
        req.method === 'PUT' ? new Response('', { status: 412 }) : undefined;
      const { call } = await connect([conflict, s.route]);
      const preview = await call('calendar_update_event', {
        eventId: 'home/dentist.ics',
        title: 'Dentist (check-up)',
      });
      const result = await call('calendar_update_event', {
        eventId: 'home/dentist.ics',
        title: 'Dentist (check-up)',
        confirmToken: preview.structuredContent?.confirmToken as string,
      });
      expect(result.isError).toBe(true);
      expect(errorText(result)).toMatch(/changed in iCloud since the preview/);
    });

    it('won’t re-read a kept time in another zone when the event’s zone isn’t IANA', async () => {
      const s = store({ 'home/tokyo.ics': tokyoWindows });
      const { call, confirm } = await connect([s.route]);
      const result = await call('calendar_update_event', {
        eventId: 'home/tokyo.ics',
        end: '2026-12-10T02:00:00Z',
      });
      expect(result.isError).toBe(true);
      expect(errorText(result)).toMatch(/Tokyo Standard Time.*both start and end/);
      expect(s.writes).toHaveLength(0);

      await confirm('calendar_update_event', {
        eventId: 'home/tokyo.ics',
        start: '2026-12-10T00:00:00Z',
        end: '2026-12-10T02:00:00Z',
      });
      expect(s.writes).toHaveLength(1);
    });

    it('lets you change an event you organized under an address you pass', async () => {
      const s = store({ 'home/alias.ics': hostedAlias });
      const { call, confirm } = await connect([s.route]);
      const refused = await call('calendar_update_event', {
        eventId: 'home/alias.ics',
        title: 'Long lunch',
      });
      expect(errorText(refused)).toMatch(/myEmails/);
      const { preview } = await confirm('calendar_update_event', {
        eventId: 'home/alias.ics',
        title: 'Long lunch',
        myEmails: ['me@custom.example'],
      });
      expect(preview.structuredContent?.preview.notifies).toMatchObject({
        attendees: ['guest@example.com'],
      });
      expect(s.writes).toHaveLength(1);

      const t = store({ 'home/alias.ics': hostedAlias });
      const del = await connect([t.route]);
      await del.confirm('calendar_delete_event', {
        eventId: 'home/alias.ics',
        myEmails: ['me@custom.example'],
      });
      expect(t.writes.map((w) => w.method)).toEqual(['DELETE']);
    });

    it('lists the attendees iCloud will email when you organized it', async () => {
      const s = store({ 'home/hosted.ics': hosted });
      const { call } = await connect([s.route]);
      const result = await call('calendar_update_event', {
        eventId: 'home/hosted.ics',
        title: 'Long lunch',
      });
      expect(result.structuredContent?.preview.notifies).toMatchObject({
        attendees: ['guest@example.com'],
      });
    });

    it.each([
      ['calendar_update_event', { title: 'Roadmap' }],
      ['calendar_delete_event', {}],
    ])('%s lists guests invited to a single occurrence of the series', async (tool, change) => {
      const notified = async (ics: string, extra: Record<string, unknown> = {}) => {
        const { call } = await connect([store({ 'home/planning.ics': ics }).route]);
        const result = await call(tool, { eventId: 'home/planning.ics', ...change, ...extra });
        expect(result.isError, errorText(result)).toBeFalsy();
        return result.structuredContent?.preview.notifies?.attendees as string[] | undefined;
      };
      const both = ['guest@example.com', 'extra@example.com'];
      expect(await notified(hostedWeekly(['guest@example.com']))).toEqual(both);
      // Also when the series itself has no guests.
      expect(await notified(hostedWeekly([]))).toEqual(['extra@example.com']);
      // A change to one occurrence only reaches that occurrence's guests.
      const occurrence = (recurrenceId: string) =>
        notified(hostedWeekly(['guest@example.com']), { recurrenceId });
      expect(await occurrence('2026-12-14T10:00:00Z')).toEqual(both);
      expect(await occurrence('2026-12-21T10:00:00Z')).toEqual(['guest@example.com']);
    });

    it('asks for myEmails when an occurrence was organized under another address', async () => {
      const s = store({ 'home/planning.ics': hostedWeekly([], 'me@custom.example') });
      const { call } = await connect([s.route]);
      const args = { eventId: 'home/planning.ics', title: 'Roadmap' };
      expect(errorText(await call('calendar_update_event', args))).toMatch(/myEmails/);
      const known = await call('calendar_update_event', {
        ...args,
        myEmails: ['me@custom.example'],
      });
      expect(known.structuredContent?.preview.notifies.attendees).toContain('extra@example.com');
    });

    it.each([
      ['calendar_update_event', { title: 'Hygienist' }],
      ['calendar_delete_event', {}],
    ])('%s says the change may have been saved when iCloud times out', async (tool, change) => {
      const s = store({ 'home/dentist.ics': dentist });
      const { confirm } = await connect([dropsAnswer(s.route, 'timeout')]);
      const { done } = await confirm(tool, { eventId: 'home/dentist.ics', ...change });
      expect(done.isError).toBe(true);
      expect(errorText(done)).toMatch(/timed out; the change may or may not have been saved/);
    });

    it.each([
      [{ eventId: 'home/invite.ics', title: 'Mine now' }, /invitation from boss@example.com/],
      [{ eventId: 'home/dentist.ics' }, /Nothing to change/],
      [{ eventId: 'home/dentist.ics', title: 'Dentist' }, /would not change anything/],
      [{ eventId: 'home/missing.ics', title: 'X' }, /No event with id home\/missing.ics/],
      [{ eventId: '../other/x.ics', title: 'X' }, /Invalid event id/],
      [
        { eventId: 'home/weekly.ics', recurrenceId: '2026-11-30T09:30:00Z', recurrenceRule: null },
        /whole series/,
      ],
      [
        { eventId: 'home/weekly.ics', recurrenceId: '2026-11-29T09:30:00Z', title: 'X' },
        /no occurrence/,
      ],
      [
        { eventId: 'home/weekly.ics', start: '2026-11-02', allDay: true },
        /time zone or all-day setting/,
      ],
    ])('refuses %j', async (args, message) => {
      const s = store({
        'home/dentist.ics': dentist,
        'home/invite.ics': invitation,
        'home/weekly.ics': weeklyEvent,
      });
      const { call } = await connect([s.route]);
      const result = await call('calendar_update_event', args);
      expect(result.isError).toBe(true);
      expect(errorText(result)).toMatch(message);
      expect(s.writes).toHaveLength(0);
    });
  });

  describe('calendar_delete_event', () => {
    it('deletes a whole event, conditional on the ETag', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const { confirm } = await connect([s.route]);
      const { preview, done } = await confirm('calendar_delete_event', {
        eventId: 'home/dentist.ics',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        action: 'delete',
        scope: 'event',
        event: { title: 'Dentist' },
      });
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        deleted: { id: 'home/dentist.ics', scope: 'event', title: 'Dentist' },
      });
      expect(s.writes.map((w) => [w.method, w.headers['if-match']])).toEqual([['DELETE', '"v1"']]);
      expect(s.objects.size).toBe(0);
    });

    it('audits a delete with the event id, scope and title', async () => {
      const s = store({ 'home/dentist.ics': dentist });
      const { confirm, lines } = await connect([s.route]);
      await confirm('calendar_delete_event', { eventId: 'home/dentist.ics' });
      const audit = lines
        .map((line) => JSON.parse(line) as Record<string, unknown>)
        .find((line) => line.msg === 'audit');
      expect(audit).toMatchObject({
        tool: 'calendar_delete_event',
        outcome: 'done',
        target: { eventId: 'home/dentist.ics', scope: 'event', title: 'Dentist', notified: 0 },
      });
    });

    it('deletes one occurrence of a series with an EXDATE', async () => {
      const s = store({ 'home/weekly.ics': weeklyEvent });
      const { confirm } = await connect([s.route]);
      await confirm('calendar_delete_event', {
        eventId: 'home/weekly.ics',
        recurrenceId: '2026-11-23T09:30:00Z',
      });
      const put = s.writes[0]!;
      expect(put.method).toBe('PUT');
      expect(put.body).toContain('EXDATE;TZID=Europe/London:20261123T093000');
      // The moved occurrence's override went with it.
      expect(put.body).not.toContain('RECURRENCE-ID');
      expect(put.body).not.toContain('Standup (moved)');
    });

    it('deletes the resource when its only occurrence goes', async () => {
      const s = store({ 'home/orphan.ics': orphanOccurrence });
      const { confirm } = await connect([s.route]);
      await confirm('calendar_delete_event', {
        eventId: 'home/orphan.ics',
        recurrenceId: '2026-12-04T15:00:00Z',
      });
      expect(s.writes.map((w) => w.method)).toEqual(['DELETE']);
    });

    it('refuses invitations from other people', async () => {
      const s = store({ 'home/single.ics': singleEvent });
      const { call } = await connect([s.route]);
      const result = await call('calendar_delete_event', { eventId: 'home/single.ics' });
      expect(errorText(result)).toMatch(/invitation from jo@example.com.*calendar_respond_to/);
      expect(s.writes).toHaveLength(0);
    });
  });

  describe('calendar_respond_to_invitation', () => {
    it('sets your reply, leaving the other attendees alone', async () => {
      const s = store({ 'home/invite.ics': invitation });
      const { confirm } = await connect([s.route]);
      const { preview, done } = await confirm('calendar_respond_to_invitation', {
        eventId: 'home/invite.ics',
        response: 'accepted',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        action: 'reply',
        scope: 'event',
        from: 'needs-action',
        to: 'accepted',
        event: { title: 'Budget review', organizer: { email: 'boss@example.com' } },
      });
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        replied: { response: 'accepted' },
      });
      const body = s.writes[0]!.body;
      expect(body).toContain('ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@example.com');
      expect(body).toContain('ATTENDEE;CN=Boss;PARTSTAT=ACCEPTED:mailto:boss@example.com');
      expect(s.writes[0]?.headers['if-match']).toBe('"v1"');
    });

    it('replies to one occurrence with an override', async () => {
      const s = store({ 'home/sync.ics': weeklyInvitation });
      const { confirm } = await connect([s.route]);
      const { preview } = await confirm('calendar_respond_to_invitation', {
        eventId: 'home/sync.ics',
        recurrenceId: '2026-12-14T10:00:00Z',
        response: 'declined',
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        scope: 'occurrence',
        from: 'accepted',
        to: 'declined',
      });
      const body = s.writes[0]!.body;
      expect(body).toContain('RECURRENCE-ID:20261214T100000Z');
      expect(body).toContain('ATTENDEE;PARTSTAT=DECLINED:mailto:owner@example.com');
      // The rest of the series is still accepted.
      expect(body).toContain('ATTENDEE;PARTSTAT=ACCEPTED:mailto:owner@example.com');
    });

    it('finds you under an address you pass', async () => {
      const s = store({
        'home/invite.ics': invitation.replace(/owner@example\.com/g, 'work@example.org'),
      });
      const { call } = await connect([s.route]);
      const without = await call('calendar_respond_to_invitation', {
        eventId: 'home/invite.ics',
        response: 'tentative',
      });
      expect(errorText(without)).toMatch(/not on this invitation’s attendee list/);
      const withEmail = await call('calendar_respond_to_invitation', {
        eventId: 'home/invite.ics',
        response: 'tentative',
        myEmails: ['work@example.org'],
      });
      expect(withEmail.structuredContent?.preview).toMatchObject({ to: 'tentative' });
    });

    it.each([
      ['home/dentist.ics', 'accepted', /no attendees/],
      ['home/hosted.ics', 'accepted', /You organized this event/],
      ['home/invite.ics', 'needs-action', /Invalid option|expected one of/i],
      ['sub-1234/whatever.ics', 'accepted', /subscribed calendar/],
    ])('refuses %s with %s', async (eventId, response, message) => {
      const s = store({
        'home/dentist.ics': dentist,
        'home/hosted.ics': hosted,
        'home/invite.ics': invitation,
      });
      const { call } = await connect([s.route]);
      const result = await call('calendar_respond_to_invitation', { eventId, response });
      expect(result.isError).toBe(true);
      expect(errorText(result)).toMatch(message);
      expect(s.writes).toHaveLength(0);
    });

    it('says when the reply is already that', async () => {
      const s = store({ 'home/sync.ics': weeklyInvitation });
      const { call } = await connect([s.route]);
      const result = await call('calendar_respond_to_invitation', {
        eventId: 'home/sync.ics',
        response: 'accepted',
      });
      expect(errorText(result)).toMatch(/already accepted/);
    });
  });

  it.each([
    ['calendar_create_event', { calendarId: 'home', title: 'X', start: '2026-12-10T09:00' }],
    ['calendar_update_event', { eventId: 'home/dentist.ics', title: 'X' }],
    ['calendar_delete_event', { eventId: 'home/dentist.ics' }],
    ['calendar_respond_to_invitation', { eventId: 'home/invite.ics', response: 'accepted' }],
  ])('%s reports rejected credentials without leaking them', async (tool, args) => {
    const { call, reportAuthFailure, lines } = await connect([
      () => new Response('', { status: 401 }),
    ]);
    const result = await call(tool, args);
    expect(result.isError).toBe(true);
    expect(errorText(result)).toMatch(/rejected the Apple ID or app-specific password/);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    const everything = JSON.stringify(result) + lines.join('\n');
    expect(everything).not.toContain(PASSWORD);
    expect(everything).not.toContain(APPLE_ID);
  });

  it('audits commits by title and changed fields, without credentials, notes or places', async () => {
    const s = store({ 'home/dentist.ics': dentist });
    const { confirm, lines } = await connect([s.route]);
    await confirm('calendar_update_event', {
      eventId: 'home/dentist.ics',
      title: 'Checkup',
      description: 'Secret notes',
      location: 'Secret place',
    });
    const logs = lines.join('\n');
    const audit = lines
      .map((line) => JSON.parse(line) as Record<string, unknown>)
      .find((line) => line.msg === 'audit');
    expect(audit).toMatchObject({
      tool: 'calendar_update_event',
      outcome: 'done',
      target: { eventId: 'home/dentist.ics', title: 'Checkup', notified: 0 },
    });
    expect((audit as { target: { fields: string } }).target.fields.split(',').sort()).toEqual(
      expect.arrayContaining(['title', 'description', 'location']),
    );
    expect(logs).not.toContain(PASSWORD);
    expect(logs).not.toContain(APPLE_ID);
    expect(logs).not.toContain('Secret notes');
    expect(logs).not.toContain('Secret place');
  });
});
