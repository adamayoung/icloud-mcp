import { Client, InMemoryTransport } from '@modelcontextprotocol/client';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import type { EventSummary } from '../../src/tools/calendar/events.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createLogger } from '../../src/util/logger.js';
import { eventsResponse, fakeICloud, multistatus, xmlResponse, type Route } from './fakeICloud.js';
import {
  allDayEvent,
  busyAllDayEvent,
  cancelledEvent,
  singleEvent,
  weeklyEvent,
} from './fixtures.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const CAL = 'https://p42-caldav.icloud.com/123456/calendars/';
const PASSWORD = 'abcd-efgh-ijkl-mnop';

/** Serve each calendar's objects to calendar-query and multiget REPORTs. */
const calendarData =
  (objects: Record<string, Record<string, string>>): Route =>
  (req) => {
    if (req.method !== 'REPORT') return undefined;
    const calendarId = req.url.slice(CAL.length).replace(/\/$/, '');
    const all = objects[calendarId];
    if (!all) return undefined;
    const entries = Object.entries(all).map(
      ([name, ics]) => [`/123456/calendars/${calendarId}/${name}`, ics] as const,
    );
    const wanted = req.body.includes('calendar-multiget')
      ? entries.filter(([href]) => req.body.includes(`<d:href>${href}</d:href>`))
      : entries;
    return xmlResponse(eventsResponse(Object.fromEntries(wanted)));
  };

async function connect(routes: Route[] = []) {
  const { fetch, requests } = fakeICloud(routes);
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const server = createMcpServer(
    {
      credentials: new AppleCredentials('me@icloud.com', PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    },
    [createCalendarTools({ fetch })],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) => {
    const result = await client.callTool({ name, arguments: args });
    return result as {
      isError?: boolean;
      structuredContent?: Record<string, unknown> & { events?: EventSummary[]; event?: unknown };
      content: { type: string; text: string }[];
    };
  };
  return { client, call, requests, lines, reportAuthFailure };
}

const objects = {
  home: { 'single.ics': singleEvent, 'weekly.ics': weeklyEvent },
  'ABC-DEF': { 'away.ics': allDayEvent },
};

describe('calendar tools', () => {
  it('registers six read-only tools and four write tools', async () => {
    const { client } = await connect();
    const { tools } = await client.listTools();
    const reads = [
      'calendar_find_free_slots',
      'calendar_get_event',
      'calendar_list_calendars',
      'calendar_list_events',
      'calendar_read_attachment',
      'calendar_search_events',
    ];
    expect(tools.map((t) => t.name).sort()).toEqual(
      [
        ...reads,
        'calendar_create_event',
        'calendar_delete_event',
        'calendar_respond_to_invitation',
        'calendar_update_event',
      ].sort(),
    );
    for (const tool of tools.filter((t) => reads.includes(t.name))) {
      expect(tool.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
    }
  });

  it('lists event calendars only', async () => {
    const { call } = await connect();
    const result = await call('calendar_list_calendars');
    expect(result.isError).toBeFalsy();
    expect(result.structuredContent).toEqual({
      calendars: [
        {
          id: 'home',
          name: 'Home',
          description: 'Family stuff',
          color: '#34AADC',
          timeZone: 'Europe/London',
          readOnly: false,
          subscribed: false,
        },
        {
          id: 'ABC-DEF',
          name: 'Shared & Work',
          description: null,
          color: null,
          timeZone: null,
          readOnly: true,
          subscribed: false,
        },
      ],
    });
  });

  it('lists events across calendars, expanded and sorted', async () => {
    const { call, requests } = await connect([calendarData(objects)]);
    const result = await call('calendar_list_events', {
      start: '2026-11-30',
      end: '2026-12-07',
      timeZone: 'Europe/London',
    });
    expect(result.isError).toBeFalsy();
    const content = result.structuredContent!;
    expect(content.range).toEqual({
      start: '2026-11-30T00:00:00.000Z',
      end: '2026-12-07T00:00:00.000Z',
    });
    expect(
      content.events!.map((e) => [e.start, e.title, e.calendarName, e.id, e.recurrenceId]),
    ).toEqual([
      ['2026-11-30T09:30:00+00:00', 'Standup', 'Home', 'home/weekly.ics', '2026-11-30T09:30:00Z'],
      ['2026-12-03T14:00:00+00:00', 'Design review', 'Home', 'home/single.ics', null],
      ['2026-12-05', 'Weekend away', 'Shared & Work', 'ABC-DEF/away.ics', null],
    ]);
    expect(content).toMatchObject({ count: 3, truncated: false });
    const reports = requests.filter((r) => r.method === 'REPORT');
    expect(reports).toHaveLength(2);
    expect(reports[0]?.body).toContain('start="20261128T220000Z" end="20261208T020000Z"');
  });

  it('filters by calendar and applies the limit', async () => {
    const { call, requests } = await connect([calendarData(objects)]);
    const result = await call('calendar_list_events', {
      start: '2026-11-01T00:00:00Z',
      end: '2026-12-31T00:00:00Z',
      calendarIds: ['home'],
      limit: 2,
    });
    expect(result.structuredContent).toMatchObject({ count: 2, truncated: true });
    expect(result.structuredContent!.events).toHaveLength(2);
    expect(requests.filter((r) => r.method === 'REPORT').map((r) => r.url)).toEqual([
      `${CAL}home/`,
    ]);
  });

  it('answers a calendar name with the id to use', async () => {
    const { call } = await connect([calendarData(objects)]);
    const result = await call('calendar_list_events', {
      start: '2026-12-01',
      end: '2026-12-02',
      calendarIds: ['home', 'HOME ', 'nope'],
    });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toBe(
      'Unknown calendar id(s): HOME , nope. calendarIds takes ids, not names: "Home" has the id ' +
        'home. Use calendar_list_calendars to find the ids.',
    );
  });

  it.each([
    [{ start: 'tomorrow', end: '2026-12-07' }, /ISO 8601/],
    [{ start: '2026-12-07', end: '2026-12-01' }, /end must be after start/],
    [{ start: '2026-01-01', end: '2027-06-01' }, /at most 366 days/],
    [{ start: '2026-12-01', end: '2026-12-02', calendarIds: ['nope'] }, /Unknown calendar id/],
  ])('rejects bad arguments %j', async (args, message) => {
    const { call } = await connect([calendarData(objects)]);
    const result = await call('calendar_list_events', args);
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(message);
  });

  it('rejects an unknown time zone', async () => {
    const { call } = await connect();
    const result = await call('calendar_list_events', {
      start: '2026-12-01',
      end: '2026-12-02',
      timeZone: 'Mars/Olympus',
    });
    expect(result.isError).toBe(true);
  });

  it('gets one event in full, and one occurrence of a series', async () => {
    const { call } = await connect([calendarData(objects)]);
    const single = await call('calendar_get_event', { eventId: 'home/single.ics' });
    expect(single.structuredContent!.event).toMatchObject({
      calendarId: 'home',
      calendarName: 'Home',
      title: 'Design review',
      description: 'Bring the mocks.\nAnd coffee.',
      attendees: [{ email: 'alex@example.com' }, { email: 'sam@example.com' }],
    });

    const moved = await call('calendar_get_event', {
      eventId: 'home/weekly.ics',
      recurrenceId: '2026-11-23T09:30:00Z',
      timeZone: 'America/New_York',
    });
    expect(moved.structuredContent!.event).toMatchObject({
      title: 'Standup (moved)',
      start: '2026-11-23T06:00:00-05:00',
    });
  });

  it.each(['../../other/x.ics', 'home', '/abs.ics', 'home/../x.ics', 'home/a/b.ics'])(
    'rejects the event id %s without calling iCloud for it',
    async (eventId) => {
      const { call, requests } = await connect([calendarData(objects)]);
      const result = await call('calendar_get_event', { eventId });
      expect(result.isError).toBe(true);
      expect(requests.filter((r) => r.method === 'REPORT')).toHaveLength(0);
    },
  );

  it('reports missing events', async () => {
    const { call } = await connect([calendarData(objects)]);
    const result = await call('calendar_get_event', { eventId: 'home/missing.ics' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toContain('No event with id home/missing.ics');
  });

  it('searches events by title, attendee and location across calendars', async () => {
    const { call } = await connect([calendarData(objects)]);
    const search = async (query: string) => {
      const result = await call('calendar_search_events', {
        query,
        start: '2026-11-01',
        end: '2026-12-31',
        timeZone: 'Europe/London',
      });
      expect(result.isError).toBeFalsy();
      return result.structuredContent!;
    };

    const byAttendee = await search('ALEX@example');
    expect(byAttendee).toMatchObject({ query: 'ALEX@example', count: 1, truncated: false });
    expect(byAttendee.events!.map((e) => e.id)).toEqual(['home/single.ics']);

    expect((await search('room 4')).events!.map((e) => e.title)).toEqual(['Design review']);
    expect((await search('jo bloggs')).events!.map((e) => e.title)).toEqual(['Design review']);
    expect((await search('design')).events!.map((e) => e.title)).toEqual(['Design review']);
    expect((await search('DÉSIGN')).events!.map((e) => e.title)).toEqual(['Design review']);
    // Only the moved occurrence of the weekly series has "(moved)" in its title.
    expect((await search('moved')).events!.map((e) => e.recurrenceId)).toEqual([
      '2026-11-23T09:30:00Z',
    ]);
    // Nov 2, 9, 23 (moved), 30 and Dec 7, 14, 21, 28; 16 Nov is cancelled.
    expect((await search('standup')).count).toBe(8);
    expect((await search('nothing like this')).events).toEqual([]);
  });

  it('limits search results to the chosen calendars', async () => {
    const { call, requests } = await connect([calendarData(objects)]);
    const result = await call('calendar_search_events', {
      query: 'away',
      start: '2026-12-01',
      end: '2026-12-31',
      calendarIds: ['home'],
    });
    expect(result.structuredContent).toMatchObject({ count: 0, events: [] });
    expect(requests.filter((r) => r.method === 'REPORT').map((r) => r.url)).toEqual([
      `${CAL}home/`,
    ]);
  });

  it.each([
    [{ query: '', start: '2026-12-01', end: '2026-12-02' }],
    [{ query: '   ', start: '2026-12-01', end: '2026-12-02' }],
    [{ query: 'x'.repeat(257), start: '2026-12-01', end: '2026-12-02' }],
    [{ query: 'x', start: '2026-12-02', end: '2026-12-01' }],
    [{ query: 'x', start: '2026-12-01', end: '2026-12-02', calendarIds: ['nope'] }],
  ])('rejects bad search arguments %j', async (args) => {
    const { call } = await connect([calendarData(objects)]);
    const result = await call('calendar_search_events', args);
    expect(result.isError).toBe(true);
  });

  const freeSlotObjects = {
    ...objects,
    'ABC-DEF': {
      'away.ics': allDayEvent,
      'cancelled.ics': cancelledEvent,
      'dayoff.ics': busyAllDayEvent,
    },
  };

  it('finds free time inside working hours, blocking busy all-day events but skipping free and cancelled ones', async () => {
    const { call } = await connect([calendarData(freeSlotObjects)]);
    const result = await call('calendar_find_free_slots', {
      start: '2026-11-30',
      end: '2026-12-05',
      durationMinutes: 30,
      timeZone: 'Europe/London',
    });
    expect(result.isError).toBeFalsy();
    const content = result.structuredContent as Record<string, unknown> & {
      slots: { start: string; end: string; minutes: number }[];
    };
    expect(content).toMatchObject({
      range: { start: '2026-11-30T00:00:00+00:00', end: '2026-12-05T00:00:00+00:00' },
      timeZone: 'Europe/London',
      durationMinutes: 30,
      workingHours: { start: '09:00', end: '17:00', days: ['mon', 'tue', 'wed', 'thu', 'fri'] },
      busyEvents: 3,
      truncated: false,
    });
    expect(content.slots.map((s) => [s.start, s.end, s.minutes])).toEqual([
      ['2026-11-30T09:00:00+00:00', '2026-11-30T09:30:00+00:00', 30],
      ['2026-11-30T10:00:00+00:00', '2026-11-30T17:00:00+00:00', 420],
      ['2026-12-01T09:00:00+00:00', '2026-12-01T17:00:00+00:00', 480],
      ['2026-12-03T09:00:00+00:00', '2026-12-03T14:00:00+00:00', 300],
      ['2026-12-03T15:00:00+00:00', '2026-12-03T17:00:00+00:00', 120],
      ['2026-12-04T09:00:00+00:00', '2026-12-04T17:00:00+00:00', 480],
    ]);
    // The busy all-day day off (Wednesday) blocks the day; the free all-day event doesn't.
    expect(content).toMatchObject({ count: 6 });
  });

  it('ignores all-day events when includeAllDayEvents is false', async () => {
    const { call } = await connect([calendarData(freeSlotObjects)]);
    const result = await call('calendar_find_free_slots', {
      start: '2026-12-02',
      end: '2026-12-03',
      durationMinutes: 30,
      timeZone: 'Europe/London',
      includeAllDayEvents: false,
    });
    expect(result.structuredContent).toMatchObject({
      busyEvents: 0,
      slots: [
        { start: '2026-12-02T09:00:00+00:00', end: '2026-12-02T17:00:00+00:00', minutes: 480 },
      ],
    });
  });

  it('honours custom hours, days, duration and busy all-day events', async () => {
    const { call } = await connect([calendarData(freeSlotObjects)]);
    const result = await call('calendar_find_free_slots', {
      start: '2026-11-30',
      end: '2026-12-05',
      durationMinutes: 90,
      timeZone: 'America/New_York',
      workdayStart: '08:00',
      workdayEnd: '10:30',
      workingDays: ['wed', 'thu'],
    });
    const slots = (result.structuredContent as { slots: { start: string; end: string }[] }).slots;
    // Wednesday is the busy day off; Thursday has the 09:00 New York design review.
    expect(slots).toEqual([]);

    const shorter = await call('calendar_find_free_slots', {
      start: '2026-11-30',
      end: '2026-12-05',
      durationMinutes: 60,
      timeZone: 'America/New_York',
      workdayStart: '08:00',
      workdayEnd: '10:30',
      workingDays: ['wed', 'thu'],
    });
    expect(
      (shorter.structuredContent as { slots: { start: string; end: string }[] }).slots,
    ).toEqual([
      { start: '2026-12-03T08:00:00-05:00', end: '2026-12-03T09:00:00-05:00', minutes: 60 },
    ]);
  });

  it.each([
    [{ timeZone: 'Mars/Olympus' }, undefined],
    [{ timeZone: undefined }, undefined],
    [{ durationMinutes: 0 }, undefined],
    [{ durationMinutes: 1441 }, undefined],
    [{ workdayStart: '9am' }, undefined],
    [{ workdayStart: '17:00', workdayEnd: '09:00' }, /workdayEnd must be after workdayStart/],
    [{ workingDays: [] }, undefined],
    [{ workingDays: ['funday'] }, undefined],
    [{ limit: 501 }, undefined],
    [{ end: '2027-12-31' }, /at most 366 days/],
    [{ calendarIds: ['nope'] }, /Unknown calendar id/],
  ])('rejects bad free-slot arguments %j', async (overrides, message) => {
    const { call } = await connect([calendarData(objects)]);
    const result = await call('calendar_find_free_slots', {
      start: '2026-12-01',
      end: '2026-12-02',
      durationMinutes: 30,
      timeZone: 'Europe/London',
      ...overrides,
    });
    expect(result.isError).toBe(true);
    if (message) expect(result.content[0]?.text).toMatch(message);
  });

  it.each(['calendar_search_events', 'calendar_find_free_slots'])(
    'reports rejected credentials from %s without leaking them',
    async (tool) => {
      const { call, reportAuthFailure, lines } = await connect([
        () => new Response('', { status: 401 }),
      ]);
      const result = await call(tool, {
        query: 'x',
        start: '2026-12-01',
        end: '2026-12-02',
        durationMinutes: 30,
        timeZone: 'Europe/London',
      });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toMatch(/rejected the Apple ID or app-specific password/);
      expect(reportAuthFailure).toHaveBeenCalledOnce();
      const everything = JSON.stringify(result) + lines.join('\n');
      expect(everything).not.toContain(PASSWORD);
      expect(everything).not.toContain('me@icloud.com');
    },
  );

  describe('invitation replies', () => {
    const invitation = (uid: string, start: string, end: string, partstat: string) =>
      [
        'BEGIN:VCALENDAR',
        'VERSION:2.0',
        'BEGIN:VEVENT',
        `UID:${uid}`,
        'DTSTAMP:20261101T000000Z',
        `DTSTART:${start}`,
        `DTEND:${end}`,
        `SUMMARY:${uid}`,
        'ORGANIZER:mailto:boss@example.com',
        `ATTENDEE;PARTSTAT=${partstat}:mailto:Owner@Example.com`,
        'ATTENDEE;PARTSTAT=ACCEPTED:mailto:pal@example.com',
        'END:VEVENT',
        'END:VCALENDAR',
      ].join('\r\n');

    const invitations = {
      home: {
        'maybe.ics': invitation('Maybe', '20261130T110000Z', '20261130T120000Z', 'TENTATIVE'),
        'nope.ics': invitation('Nope', '20261130T130000Z', '20261130T140000Z', 'DECLINED'),
        'later.ics': invitation('Later', '20261130T150000Z', '20261130T153000Z', 'NEEDS-ACTION'),
      },
      'ABC-DEF': {},
    };

    /** The principal's addresses, as iCloud returns them. */
    const principal =
      (address = 'owner@example.com'): Route =>
      (req) =>
        req.method === 'PROPFIND' && req.body.includes('calendar-user-address-set')
          ? xmlResponse(
              multistatus(
                `<response><href>/123456/principal/</href><propstat><prop><cal:calendar-user-address-set><href>mailto:${address}</href></cal:calendar-user-address-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
              ),
            )
          : undefined;

    it('shows the owner’s reply on each invitation, and null on other events', async () => {
      const { call, lines } = await connect([
        principal(),
        calendarData({ ...invitations, 'ABC-DEF': { 'away.ics': allDayEvent } }),
      ]);
      const result = await call('calendar_list_events', { start: '2026-11-30', end: '2026-12-07' });
      expect(result.isError).toBeFalsy();
      expect(result.structuredContent?.events?.map((e) => [e.title, e.myResponse])).toEqual([
        ['Maybe', 'tentative'],
        ['Nope', 'declined'],
        ['Later', 'needs-action'],
        ['Weekend away', null],
      ]);
      const everything = JSON.stringify(result) + lines.join('\n');
      expect(everything).not.toContain(PASSWORD);
    });

    it('matches extra addresses the caller names', async () => {
      const { call } = await connect([
        principal('someone-else@example.com'),
        calendarData(invitations),
      ]);
      const without = await call('calendar_search_events', {
        query: 'maybe',
        start: '2026-11-30',
        end: '2026-12-01',
      });
      expect(without.structuredContent?.events?.[0]?.myResponse).toBeNull();
      const withEmail = await call('calendar_search_events', {
        query: 'maybe',
        start: '2026-11-30',
        end: '2026-12-01',
        myEmails: ['owner@example.com'],
      });
      expect(withEmail.structuredContent?.events?.[0]?.myResponse).toBe('tentative');
    });

    it('skips the principal lookup when no event is an invitation', async () => {
      const { call, requests } = await connect([
        principal(),
        calendarData({ home: {}, 'ABC-DEF': { 'away.ics': allDayEvent } }),
      ]);
      const result = await call('calendar_list_events', { start: '2026-11-30', end: '2026-12-07' });
      expect(result.isError).toBeFalsy();
      expect(requests.some((r) => r.body.includes('calendar-user-address-set'))).toBe(false);
    });

    it('shows the reply on a single event', async () => {
      const { call } = await connect([principal(), calendarData(invitations)]);
      const result = await call('calendar_get_event', { eventId: 'home/maybe.ics' });
      expect(result.structuredContent?.event).toMatchObject({ myResponse: 'tentative' });
    });

    it('rejects malformed extra addresses', async () => {
      const { call } = await connect([principal(), calendarData(invitations)]);
      const result = await call('calendar_list_events', {
        start: '2026-11-30',
        end: '2026-12-01',
        myEmails: ['not an email'],
      });
      expect(result.isError).toBe(true);
    });

    it('finds free time: declined never blocks, maybes are soft unless asked', async () => {
      const { call } = await connect([principal(), calendarData(invitations)]);
      const args = {
        start: '2026-11-30',
        end: '2026-12-01',
        durationMinutes: 30,
        timeZone: 'Europe/London',
      };
      const soft = await call('calendar_find_free_slots', args);
      expect(soft.isError).toBeFalsy();
      expect(soft.structuredContent).toMatchObject({
        busyEvents: 1,
        declinedEvents: 1,
        tentativeEvents: 1,
        slots: [
          {
            start: '2026-11-30T09:00:00+00:00',
            end: '2026-11-30T15:00:00+00:00',
            minutes: 360,
            tentativeOverlaps: [
              {
                id: 'home/maybe.ics',
                recurrenceId: null,
                title: 'Maybe',
                start: '2026-11-30T11:00:00+00:00',
                end: '2026-11-30T12:00:00+00:00',
              },
            ],
          },
          { start: '2026-11-30T15:30:00+00:00', end: '2026-11-30T17:00:00+00:00', minutes: 90 },
        ],
      });
      const second = (soft.structuredContent?.slots as Record<string, unknown>[])[1];
      expect(second).not.toHaveProperty('tentativeOverlaps');

      const hard = await call('calendar_find_free_slots', { ...args, tentativeIsBusy: true });
      expect(hard.structuredContent).toMatchObject({
        busyEvents: 2,
        declinedEvents: 1,
        tentativeEvents: 0,
        slots: [
          { start: '2026-11-30T09:00:00+00:00', end: '2026-11-30T11:00:00+00:00', minutes: 120 },
          { start: '2026-11-30T12:00:00+00:00', end: '2026-11-30T15:00:00+00:00', minutes: 180 },
          { start: '2026-11-30T15:30:00+00:00', end: '2026-11-30T17:00:00+00:00', minutes: 90 },
        ],
      });
    });
  });

  it('reports rejected credentials to the rate limiter without leaking them', async () => {
    const { call, reportAuthFailure, lines } = await connect([
      () => new Response('', { status: 401 }),
    ]);
    const result = await call('calendar_list_calendars');
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/rejected the Apple ID or app-specific password/);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    const everything = JSON.stringify(result) + lines.join('\n');
    expect(everything).not.toContain(PASSWORD);
    expect(everything).not.toContain('me@icloud.com');
  });
});
