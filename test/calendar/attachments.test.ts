import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { feedResourceName } from '../../src/tools/calendar/events.js';
import type { FeedFetcher } from '../../src/tools/calendar/feed.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';
import { makePdf, PNG } from '../attachment/samples.js';
import {
  calendarsWithSubscriptionResponse,
  eventsResponse,
  fakeICloud,
  HOME,
  xmlResponse,
  type Route,
} from './fakeICloud.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const MANAGED = 'https://p42-caldav.icloud.com/123456/calendars/attachments/AbC123/agenda.pdf';
const PDF = makePdf('Agenda item one');

const wrap = (...lines: string[]) =>
  [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//Apple Inc.//iCloud//EN',
    'BEGIN:VEVENT',
    'UID:attach-1',
    'DTSTAMP:20261101T120000Z',
    'DTSTART:20261210T100000Z',
    'DTEND:20261210T110000Z',
    'SUMMARY:Planning',
    ...lines,
    'END:VEVENT',
    'END:VCALENDAR',
  ].join('\r\n');

const withAttachments = wrap(
  `ATTACH;VALUE=BINARY;ENCODING=BASE64;FMTTYPE=image/png;X-APPLE-FILENAME=dot.png:${PNG.toString('base64')}`,
  `ATTACH;MANAGED-ID=AbC123;FILENAME=agenda.pdf;FMTTYPE=application/pdf;SIZE=${PDF.length}:${MANAGED}`,
  'ATTACH;FMTTYPE=application/vnd.google-apps.document:https://docs.example.com/d/xyz',
  // Claims to be managed but points off iCloud: treated as a link, never fetched.
  'ATTACH;MANAGED-ID=evil;FILENAME=x.pdf:https://attacker.example.com/x.pdf',
);

const feedWithAttachment = [
  'BEGIN:VCALENDAR',
  'VERSION:2.0',
  'BEGIN:VEVENT',
  'UID:feed-1@example.com',
  'DTSTAMP:20261101T120000Z',
  'DTSTART:20261210T100000Z',
  'DTEND:20261210T110000Z',
  'SUMMARY:Feed event',
  `ATTACH;MANAGED-ID=x;FILENAME=agenda.pdf:${MANAGED}`,
  `ATTACH;VALUE=BINARY;ENCODING=BASE64;FMTTYPE=text/plain:${Buffer.from('hello').toString('base64')}`,
  'END:VEVENT',
  'END:VCALENDAR',
].join('\r\n');

const EVENT_ID = 'home/planning.ics';
const FEED_EVENT_ID = `sub-1234/${feedResourceName('feed-1@example.com')}`;

function routes(managed: Route): Route[] {
  return [
    (req) =>
      req.method === 'PROPFIND' && req.url === HOME
        ? xmlResponse(calendarsWithSubscriptionResponse())
        : undefined,
    (req) =>
      req.method === 'REPORT' &&
      req.url === `${HOME}home/` &&
      req.body.includes('/123456/calendars/home/planning.ics')
        ? xmlResponse(eventsResponse({ '/123456/calendars/home/planning.ics': withAttachments }))
        : undefined,
    managed,
  ];
}

const servesPdf: Route = (req) =>
  req.method === 'GET' && req.url === MANAGED
    ? new Response(PDF, { status: 200, headers: { 'Content-Type': 'application/pdf' } })
    : undefined;

async function connect(managed: Route = servesPdf) {
  const { fetch, requests } = fakeICloud(routes(managed));
  const fetchFeed = vi.fn<FeedFetcher>().mockResolvedValue(feedWithAttachment);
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
  const call = async (name: string, args: Record<string, unknown>) =>
    (await client.callTool({ name, arguments: args })) as {
      isError?: boolean;
      structuredContent?: Record<string, unknown>;
      content: { type: string; text?: string; data?: string; mimeType?: string }[];
    };
  const read = (args: Record<string, unknown>) => call('calendar_read_attachment', args);
  return { client, call, read, requests, lines, reportAuthFailure };
}

const infoOf = (result: { content: { text?: string }[] }) =>
  JSON.parse(result.content[0]?.text ?? '{}') as Record<string, unknown>;

describe('calendar attachments', () => {
  it('registers calendar_read_attachment as read-only', async () => {
    const { client } = await connect();
    const { tools } = await client.listTools();
    const tool = tools.find((t) => t.name === 'calendar_read_attachment');
    expect(tool?.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
    expect(tool?.inputSchema.required).toEqual(['eventId', 'index']);
  });

  it('lists attachments in calendar_get_event without their data or iCloud address', async () => {
    const { call } = await connect();
    const result = await call('calendar_get_event', { eventId: EVENT_ID });
    const event = result.structuredContent?.event as { attachments: unknown[] };
    expect(event.attachments).toEqual([
      {
        index: 1,
        filename: 'dot.png',
        mimeType: 'image/png',
        size: PNG.length,
        source: 'inline',
        url: null,
      },
      {
        index: 2,
        filename: 'agenda.pdf',
        mimeType: 'application/pdf',
        size: PDF.length,
        source: 'icloud',
        url: null,
      },
      {
        index: 3,
        filename: 'xyz',
        mimeType: 'application/vnd.google-apps.document',
        size: null,
        source: 'link',
        url: 'https://docs.example.com/d/xyz',
      },
      {
        index: 4,
        filename: 'x.pdf',
        mimeType: null,
        size: null,
        source: 'link',
        url: 'https://attacker.example.com/x.pdf',
      },
    ]);
    expect(JSON.stringify(result)).not.toContain(PNG.toString('base64'));
    expect(JSON.stringify(result)).not.toContain('AbC123');
  });

  it('shows an inline image without any extra request', async () => {
    const { read, requests } = await connect();
    const result = await read({ eventId: EVENT_ID, index: 1 });
    expect(result.isError).toBeFalsy();
    expect(infoOf(result)).toEqual({
      eventId: EVENT_ID,
      index: 1,
      source: 'inline',
      filename: 'dot.png',
      mimeType: 'image/png',
      size: PNG.length,
      format: 'image',
    });
    expect(result.content[1]).toEqual({
      type: 'image',
      data: PNG.toString('base64'),
      mimeType: 'image/png',
    });
    expect(requests.map((r) => r.method)).not.toContain('GET');
  });

  it('downloads an iCloud attachment with GET and the caller’s credentials', async () => {
    const { read, requests } = await connect();
    const result = await read({ eventId: EVENT_ID, index: 2 });
    expect(result.isError).toBeFalsy();
    expect(infoOf(result)).toMatchObject({ source: 'icloud', format: 'pdf-text', pages: 1 });
    expect(result.content[1]?.text).toBe('--- Page 1 ---\nAgenda item one');
    const get = requests.find((r) => r.method === 'GET');
    expect(get?.url).toBe(MANAGED);
    expect(get?.headers.authorization).toMatch(/^Basic /);
    expect(requests.every((r) => ['PROPFIND', 'REPORT', 'GET'].includes(r.method))).toBe(true);
  });

  it('follows a redirect to Apple’s content host without credentials', async () => {
    const CDN = 'https://cvws.icloud-content.com/B/signed/agenda.pdf';
    const { read, requests } = await connect((req) => {
      if (req.method === 'GET' && req.url === MANAGED) {
        return new Response(null, { status: 302, headers: { Location: CDN } });
      }
      if (req.method === 'GET' && req.url === CDN) return new Response(PDF, { status: 200 });
      return undefined;
    });
    const result = await read({ eventId: EVENT_ID, index: 2 });
    expect(result.isError).toBeFalsy();
    expect(result.content[1]?.text).toContain('Agenda item one');
    const cdn = requests.find((r) => r.url === CDN);
    expect(cdn?.headers).not.toHaveProperty('authorization');
  });

  it('refuses a redirect anywhere else', async () => {
    const { read, requests } = await connect((req) =>
      req.method === 'GET' && req.url === MANAGED
        ? new Response(null, {
            status: 302,
            headers: { Location: 'https://attacker.example.com/steal' },
          })
        : undefined,
    );
    const result = await read({ eventId: EVENT_ID, index: 2 });
    expect(result.isError).toBe(true);
    expect(requests.some((r) => r.url.includes('attacker'))).toBe(false);
  });

  it('never fetches links, including ones that only claim to be managed', async () => {
    const { read, requests } = await connect();
    for (const index of [3, 4]) {
      const result = await read({ eventId: EVENT_ID, index });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toMatch(/is a link, which is not downloaded/);
    }
    expect(requests.some((r) => r.method === 'GET')).toBe(false);
  });

  it('refuses an iCloud attachment bigger than the limit', async () => {
    const { read } = await connect((req) =>
      req.method === 'GET' && req.url === MANAGED
        ? new Response(PDF, {
            status: 200,
            headers: { 'Content-Length': String(50 * 1024 * 1024) },
          })
        : undefined,
    );
    const result = await read({ eventId: EVENT_ID, index: 2 });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/over the 10.0 MB limit/);
  });

  it('reads inline attachments of subscribed events but never sends them credentials', async () => {
    const { read, requests } = await connect();
    const inline = await read({ eventId: FEED_EVENT_ID, index: 2 });
    expect(inline.isError).toBeFalsy();
    expect(inline.content[1]?.text).toBe('hello');
    const managed = await read({ eventId: FEED_EVENT_ID, index: 1 });
    expect(managed.isError).toBe(true);
    expect(requests.some((r) => r.method === 'GET')).toBe(false);
  });

  it('explains a missing attachment index or event', async () => {
    const { read } = await connect();
    const missing = await read({ eventId: EVENT_ID, index: 9 });
    expect(missing.content[0]?.text).toMatch(/has 4 attachment\(s\); there is no index 9/);
    const noEvent = await read({ eventId: 'home/nope.ics', index: 1 });
    expect(noEvent.isError).toBe(true);
    expect(noEvent.content[0]?.text).toMatch(/Not found/);
    const bad = await read({ eventId: '../x', index: 1 });
    expect(bad.isError).toBe(true);
  });

  it('reports rejected credentials without leaking them', async () => {
    const { read, lines, reportAuthFailure } = await connect((req) =>
      req.method === 'GET' ? new Response('', { status: 401 }) : undefined,
    );
    const result = await read({ eventId: EVENT_ID, index: 2 });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    expect(lines.join('\n')).not.toContain(PASSWORD);
    expect(JSON.stringify(result)).not.toContain(PASSWORD);
  });
});
