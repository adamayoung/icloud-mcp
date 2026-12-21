import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import type { EventSummary } from '../../src/tools/calendar/events.js';
import { feedResourceName } from '../../src/tools/calendar/events.js';
import { FeedError, type FeedFetcher } from '../../src/tools/calendar/feed.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createLogger } from '../../src/util/logger.js';
import {
  FEED_URL,
  HOME,
  calendarsWithSubscriptionResponse,
  eventsResponse,
  fakeICloud,
  xmlResponse,
  type Route,
} from './fakeICloud.js';
import { googleFeed, singleEvent } from './fixtures.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const STANDUP_ID = `sub-1234/${feedResourceName('standup@google.com')}`;

const routes = (source: string | null = FEED_URL): Route[] => [
  (req) =>
    req.method === 'PROPFIND' && req.url === HOME
      ? xmlResponse(calendarsWithSubscriptionResponse(source))
      : undefined,
  (req) =>
    req.method === 'REPORT' && req.url === `${HOME}home/`
      ? xmlResponse(eventsResponse({ '/123456/calendars/home/single.ics': singleEvent }))
      : req.method === 'REPORT'
        ? xmlResponse(eventsResponse({}))
        : undefined,
];

async function connect(fetchFeed: FeedFetcher, source: string | null = FEED_URL) {
  const { fetch, requests } = fakeICloud(routes(source));
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const server = createMcpServer(
    {
      credentials: new AppleCredentials('me@icloud.com', PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    },
    [createCalendarTools({ fetch, fetchFeed })],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) =>
    (await client.callTool({ name, arguments: args })) as {
      isError?: boolean;
      structuredContent?: Record<string, unknown> & { events?: EventSummary[] };
      content: { type: string; text: string }[];
    };
  /** Everything a caller or the logs could see, to check no secret leaks. */
  const seen = (result: unknown) => JSON.stringify(result) + lines.join('\n');
  return { call, requests, lines, seen, reportAuthFailure };
}

const servesFeed = () => vi.fn<FeedFetcher>().mockResolvedValue(googleFeed);

describe('subscribed calendars', () => {
  it('lists a subscribed calendar alongside the iCloud ones', async () => {
    const { call, seen } = await connect(servesFeed());
    const result = await call('calendar_list_calendars');
    expect(result.isError).toBeFalsy();
    const calendars = result.structuredContent?.calendars as Record<string, unknown>[];
    expect(calendars.map((c) => [c.id, c.subscribed])).toEqual([
      ['home', false],
      ['ABC-DEF', false],
      ['sub-1234', true],
    ]);
    expect(calendars[2]).toMatchObject({ name: 'Google Work', readOnly: true, color: '#FF2968' });
    expect(seen(result)).not.toContain('s3cr3t');
  });

  it('lists feed events with recurrences and overrides expanded, without the feed URL', async () => {
    const fetchFeed = servesFeed();
    const { call, requests, seen } = await connect(fetchFeed);
    const result = await call('calendar_list_events', {
      start: '2026-11-30',
      end: '2026-12-04',
      timeZone: 'Europe/London',
    });
    expect(result.isError).toBeFalsy();
    const work = result.structuredContent?.events?.filter((e) => e.calendarId === 'sub-1234');
    expect(work?.map((e) => [e.title, e.start])).toEqual([
      ['Stand-up', '2026-11-30T09:30:00+00:00'],
      ['Stand-up (moved)', '2026-12-02T11:00:00+00:00'],
      ['Sprint planning', '2026-12-03T14:00:00+00:00'],
    ]);
    expect(work?.[0]).toMatchObject({ id: STANDUP_ID, calendarName: 'Google Work' });
    // iCloud events are still there.
    expect(result.structuredContent?.events?.some((e) => e.calendarId === 'home')).toBe(true);
    expect(result.structuredContent).not.toHaveProperty('unavailableCalendars');

    // The feed is fetched once, by the feed fetcher, never through the credentialed CalDAV fetch.
    expect(fetchFeed).toHaveBeenCalledOnce();
    expect(fetchFeed.mock.calls[0]?.[0].href).toBe(FEED_URL);
    expect(requests.every((r) => r.url.includes('icloud.com'))).toBe(true);
    expect(requests.some((r) => r.url.includes('sub-1234'))).toBe(false);
    expect(seen(result)).not.toContain('s3cr3t');
  });

  it('searches and finds free time using feed events', async () => {
    const { call } = await connect(servesFeed());
    const search = await call('calendar_search_events', {
      query: 'planning',
      start: '2026-11-30',
      end: '2026-12-07',
    });
    expect(search.structuredContent?.events?.map((e) => e.title)).toEqual(['Sprint planning']);

    const free = await call('calendar_find_free_slots', {
      start: '2026-12-03',
      end: '2026-12-04',
      durationMinutes: 30,
      timeZone: 'Europe/London',
      calendarIds: ['sub-1234'],
    });
    expect(free.structuredContent?.slots).toEqual([
      { start: '2026-12-03T09:00:00+00:00', end: '2026-12-03T14:00:00+00:00', minutes: 300 },
      { start: '2026-12-03T15:00:00+00:00', end: '2026-12-03T17:00:00+00:00', minutes: 120 },
    ]);
  });

  it('infers the feed owner to show their replies, and treats maybes as soft in free time', async () => {
    // Google's private feed lists only the calendar's owner as an attendee.
    const invited = (
      uid: string,
      start: string,
      end: string,
      partstat: string,
      organizer: string,
    ) =>
      [
        'BEGIN:VEVENT',
        `UID:${uid}@google.com`,
        'DTSTAMP:20261201T000000Z',
        `DTSTART:${start}`,
        `DTEND:${end}`,
        `SUMMARY:${uid}`,
        `ORGANIZER:mailto:${organizer}`,
        `ATTENDEE;CN=worker@example.com;PARTSTAT=${partstat}:mailto:worker@example.com`,
        'END:VEVENT',
      ].join('\r\n');
    const feed = [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      invited('all-hands', '20261203T100000Z', '20261203T110000Z', 'TENTATIVE', 'lead@example.com'),
      invited('one-to-one', '20261203T130000Z', '20261203T133000Z', 'ACCEPTED', 'boss@example.com'),
      'END:VCALENDAR',
    ].join('\r\n');
    const { call, seen } = await connect(vi.fn<FeedFetcher>().mockResolvedValue(feed));

    const list = await call('calendar_list_events', {
      start: '2026-12-03',
      end: '2026-12-04',
      calendarIds: ['sub-1234'],
    });
    expect(list.structuredContent?.events?.map((e) => [e.title, e.myResponse])).toEqual([
      ['all-hands', 'tentative'],
      ['one-to-one', 'accepted'],
    ]);

    const event = await call('calendar_get_event', {
      eventId: `sub-1234/${feedResourceName('all-hands@google.com')}`,
    });
    expect(event.structuredContent?.event).toMatchObject({ myResponse: 'tentative' });

    const free = await call('calendar_find_free_slots', {
      start: '2026-12-03',
      end: '2026-12-04',
      durationMinutes: 30,
      timeZone: 'Europe/London',
      calendarIds: ['sub-1234'],
    });
    expect(free.structuredContent).toMatchObject({
      busyEvents: 1,
      tentativeEvents: 1,
      slots: [
        {
          start: '2026-12-03T09:00:00+00:00',
          end: '2026-12-03T13:00:00+00:00',
          tentativeOverlaps: [{ title: 'all-hands', calendarName: 'Google Work' }],
        },
        { start: '2026-12-03T13:30:00+00:00', end: '2026-12-03T17:00:00+00:00' },
      ],
    });
    expect(seen(free)).not.toContain('s3cr3t');
    expect(seen(free)).not.toContain(PASSWORD);
  });

  it('does not free the time of the only invitation in a feed because its guest declined', async () => {
    const feed = [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'BEGIN:VEVENT',
      'UID:lunch@example.com',
      'DTSTART:20261203T120000Z',
      'DTEND:20261203T130000Z',
      'SUMMARY:Lunch',
      'ORGANIZER:mailto:owner@example.com',
      'ATTENDEE;PARTSTAT=DECLINED:mailto:guest@example.com',
      'END:VEVENT',
      'END:VCALENDAR',
    ].join('\r\n');
    const { call } = await connect(vi.fn<FeedFetcher>().mockResolvedValue(feed));
    const free = await call('calendar_find_free_slots', {
      start: '2026-12-03',
      end: '2026-12-04',
      durationMinutes: 30,
      timeZone: 'Europe/London',
      calendarIds: ['sub-1234'],
    });
    expect(free.structuredContent).toMatchObject({
      busyEvents: 1,
      declinedEvents: 0,
      slots: [{ end: '2026-12-03T12:00:00+00:00' }, { start: '2026-12-03T13:00:00+00:00' }],
    });
  });

  it.each([
    ['no DTSTART', ['SUMMARY:Broken']],
    ['an unreadable DTSTART', ['SUMMARY:Broken', 'DTSTART:soon']],
    ['an empty UNTIL', ['SUMMARY:Broken', 'DTSTART:20261203T080000Z', 'RRULE:FREQ=DAILY;UNTIL=']],
    // ical.js refuses to parse the whole file over this one.
    ['an unknown RRULE', ['SUMMARY:Broken', 'DTSTART:20261203T080000Z', 'RRULE:FREQ=SOMETIMES']],
  ])('leaves out a feed event with %s and reads everything else', async (_name, lines) => {
    const feed = googleFeed.replace(
      'END:VCALENDAR',
      ['BEGIN:VEVENT', 'UID:broken@example.com', ...lines, 'END:VEVENT', 'END:VCALENDAR'].join(
        '\r\n',
      ),
    );
    const { call, seen } = await connect(vi.fn<FeedFetcher>().mockResolvedValue(feed));
    const range = { start: '2026-12-03', end: '2026-12-04' };
    const unreadableEvents = {
      count: 1,
      events: [{ calendarId: 'sub-1234', calendarName: 'Google Work', title: 'Broken' }],
    };

    const list = await call('calendar_list_events', range);
    expect(list.isError).toBeFalsy();
    expect(list.structuredContent?.events?.map((e) => e.title).sort()).toEqual([
      'Design review',
      'Sprint planning',
    ]);
    expect(list.structuredContent).toMatchObject({ unreadableEvents });

    const search = await call('calendar_search_events', { ...range, query: 'planning' });
    expect(search.structuredContent).toMatchObject({ count: 1, unreadableEvents });

    const free = await call('calendar_find_free_slots', {
      ...range,
      durationMinutes: 30,
      timeZone: 'Europe/London',
    });
    expect(free.structuredContent).toMatchObject({ busyEvents: 2, unreadableEvents });

    const event = await call('calendar_get_event', {
      eventId: `sub-1234/${feedResourceName('broken@example.com')}`,
    });
    expect(event.isError).toBe(true);
    expect(event.content[0]?.text).toMatch(/No event with id/);
    expect(seen([list, search, free, event])).not.toContain('s3cr3t');
    expect(seen([list, search, free, event])).not.toContain(PASSWORD);
  });

  it('reports a feed that is not readable at all as unavailable', async () => {
    const feed = 'BEGIN:VCALENDAR\r\nnot a calendar line\r\nEND:VCALENDAR';
    const { call } = await connect(vi.fn<FeedFetcher>().mockResolvedValue(feed));
    const result = await call('calendar_list_events', { start: '2026-12-01', end: '2026-12-05' });
    expect(result.structuredContent?.events?.length).toBeGreaterThan(0);
    expect(result.structuredContent?.unavailableCalendars).toEqual([
      expect.objectContaining({
        calendarId: 'sub-1234',
        reason: expect.stringMatching(/readable/),
      }),
    ]);
  });

  it('gets a feed event, and one occurrence of it', async () => {
    const { call, seen } = await connect(servesFeed());
    const series = await call('calendar_get_event', { eventId: STANDUP_ID });
    expect(series.isError).toBeFalsy();
    expect(series.structuredContent?.event).toMatchObject({
      id: STANDUP_ID,
      title: 'Stand-up',
      calendarId: 'sub-1234',
      recurrenceRule: 'FREQ=WEEKLY;BYDAY=MO,WE',
    });

    const listed = await call('calendar_list_events', { start: '2026-12-02', end: '2026-12-03' });
    const moved = listed.structuredContent?.events?.find((e) => e.title === 'Stand-up (moved)');
    expect(moved?.recurrenceId).toBeTruthy();
    const occurrence = await call('calendar_get_event', {
      eventId: STANDUP_ID,
      recurrenceId: moved?.recurrenceId,
    });
    expect(occurrence.structuredContent?.event).toMatchObject({ title: 'Stand-up (moved)' });
    expect(seen([series, occurrence])).not.toContain('s3cr3t');

    const missing = await call('calendar_get_event', {
      eventId: `sub-1234/${feedResourceName('nope')}`,
    });
    expect(missing.isError).toBe(true);
    expect(missing.content[0]?.text).toMatch(/No event with id/);
  });

  it('skips a failing feed but still lists the other calendars, and says so', async () => {
    const fetchFeed = vi
      .fn<FeedFetcher>()
      .mockRejectedValue(new FeedError('The subscribed calendar’s feed returned HTTP 404'));
    const { call, seen } = await connect(fetchFeed);
    const result = await call('calendar_list_events', { start: '2026-12-01', end: '2026-12-05' });
    expect(result.isError).toBeFalsy();
    expect(result.structuredContent?.events?.length).toBeGreaterThan(0);
    expect(result.structuredContent?.unavailableCalendars).toEqual([
      {
        calendarId: 'sub-1234',
        name: 'Google Work',
        reason: 'The subscribed calendar’s feed returned HTTP 404',
      },
    ]);

    const event = await call('calendar_get_event', { eventId: STANDUP_ID });
    expect(event.isError).toBe(true);
    expect(event.content[0]?.text).toMatch(/HTTP 404/);
    expect(seen([result, event])).not.toContain('s3cr3t');
    expect(seen([result, event])).not.toContain(PASSWORD);
  });

  it('reports a subscription with no feed address as unavailable', async () => {
    const fetchFeed = servesFeed();
    const { call } = await connect(fetchFeed, null);
    const result = await call('calendar_list_events', { start: '2026-12-01', end: '2026-12-05' });
    expect(result.structuredContent?.unavailableCalendars).toEqual([
      expect.objectContaining({ calendarId: 'sub-1234', reason: expect.stringMatching(/address/) }),
    ]);
    expect(fetchFeed).not.toHaveBeenCalled();
  });

  it('still reports rejected iCloud credentials', async () => {
    const fetchFeed = servesFeed();
    const { fetch } = fakeICloud([() => new Response('', { status: 401 })]);
    const reportAuthFailure = vi.fn();
    const server = createMcpServer(
      {
        credentials: new AppleCredentials('me@icloud.com', PASSWORD),
        logger: createLogger({ level: 'debug', sink: () => undefined }),
        reportAuthFailure,
        confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
      },
      [createCalendarTools({ fetch, fetchFeed })],
    );
    const [a, b] = InMemoryTransport.createLinkedPair();
    const client = new Client({ name: 'test', version: '0.0.0' });
    await Promise.all([server.connect(b), client.connect(a)]);
    const result = await client.callTool({
      name: 'calendar_list_events',
      arguments: { start: '2026-12-01', end: '2026-12-05' },
    });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    expect(fetchFeed).not.toHaveBeenCalled();
  });
});
