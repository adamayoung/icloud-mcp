import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import type { EventSummary } from '../../src/tools/calendar/events.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createLogger } from '../../src/util/logger.js';
import { eventsResponse, fakeICloud, xmlResponse, type Route } from './fakeICloud.js';
import { allDayEvent, singleEvent, weeklyEvent } from './fixtures.js';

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
  it('registers three read-only tools', async () => {
    const { client } = await connect();
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name).sort()).toEqual([
      'calendar_get_event',
      'calendar_list_calendars',
      'calendar_list_events',
    ]);
    expect(tools.every((t) => t.annotations?.readOnlyHint === true)).toBe(true);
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
        },
        {
          id: 'ABC-DEF',
          name: 'Shared & Work',
          description: null,
          color: null,
          timeZone: null,
          readOnly: true,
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
    expect(reports[0]?.body).toContain('start="20261130T000000Z" end="20261207T000000Z"');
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
