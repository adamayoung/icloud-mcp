import { once } from 'node:events';
import { createServer, type IncomingMessage, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { fileURLToPath } from 'node:url';
import {
  calendarsResponseWith,
  escape,
  eventsResponse,
  homeResponse as calendarHomeResponse,
  multistatus as calendarMultistatus,
} from '../calendar/icloudXml.js';
import {
  addressBooksResponse,
  cardsResponse,
  homeResponse as contactsHomeResponse,
  membersResponse,
  multistatus as cardMultistatus,
  principalResponse,
} from '../contacts/icloudXml.js';
import { fixture } from '../fixtures.js';

/**
 * iCloud's calendar and contacts servers, enough of them for either MCP server to talk to over
 * plain HTTP on this machine. One address answers for both, told apart by path. It keeps state: a
 * PUT or DELETE is checked against the ETag, changes the sync token and is there on the next read.
 * `npx tsx test/blackbox/icloud.ts` runs it on its own.
 */
export const APPLE_ID = 'me@icloud.com';
export const PASSWORD = 'abcd-efgh-ijkl-mnop';

/**
 * Sent by a client that thinks it is talking to iCloud itself: the fake then answers with iCloud's
 * own addresses rather than its local one. See `tsServer.ts`.
 */
export const ORIGINAL_HOST_HEADER = 'x-original-host';

const CALENDAR_HOME = '/123456/calendars/';
const CONTACTS_HOME = '/123456/carddav/';
const BOOK = `${CONTACTS_HOME}card/`;

export interface DavRequest {
  method: string;
  path: string;
  headers: IncomingMessage['headers'];
  body: string;
}

interface Answer {
  status: number;
  body?: string;
  headers?: Record<string, string>;
}

/** Calendar objects by `<calendar>/<resource>`, and contacts by resource name. */
export interface ICloudContents {
  events?: Record<string, string>;
  cards?: Record<string, string>;
}

/** Resources with ETags, and what changed since any earlier version. */
class Collection {
  readonly items = new Map<string, { data: string; etag: string; version: number }>();
  readonly removed = new Map<string, number>();
  version = 1;

  constructor(contents: Record<string, string>) {
    for (const [path, data] of Object.entries(contents)) {
      this.items.set(path, { data, etag: '"v1"', version: 1 });
    }
  }

  write({ method, headers, body }: DavRequest, path: string): Answer {
    const existing = this.items.get(path);
    const ifMatch = headers['if-match'];
    if (
      (headers['if-none-match'] === '*' && existing !== undefined) ||
      (ifMatch !== undefined && existing?.etag !== ifMatch)
    ) {
      return { status: 412 };
    }
    if (method === 'DELETE') {
      if (existing === undefined) return { status: 404 };
      this.items.delete(path);
      this.removed.set(path, ++this.version);
      return { status: 204 };
    }
    return { status: existing === undefined ? 201 : 204, headers: { ETag: this.put(path, body) } };
  }

  put(path: string, data: string): string {
    const version = ++this.version;
    const etag = `"v${version}"`;
    this.items.set(path, { data, etag, version });
    this.removed.delete(path);
    return etag;
  }

  /** The items whose paths `wanted` accepts, as path -> value maps for the XML builders. */
  select(prefix: string, wanted: (href: string) => boolean) {
    const found = [...this.items].filter(([path]) => wanted(prefix + path));
    return {
      data: Object.fromEntries(found.map(([path, { data }]) => [prefix + path, data])),
      etags: Object.fromEntries(found.map(([path, { etag }]) => [prefix + path, etag])),
    };
  }
}

export class FakeICloud {
  /** Every request, in order. */
  readonly requests: DavRequest[] = [];
  /** Answers instead of the fake when it returns something, e.g. to be iCloud on a bad day. */
  intercept: ((request: DavRequest) => Answer | undefined) | undefined;
  events = new Collection({});
  cards = new Collection({});
  /** Where it listens, for both services. */
  url = '';
  #server: Server | undefined;

  /** Start again with these contents. */
  reset(contents: ICloudContents = {}): void {
    this.events = new Collection(contents.events ?? {});
    this.cards = new Collection(contents.cards ?? {});
    this.requests.length = 0;
    this.intercept = undefined;
  }

  /** The requests that could have changed something. */
  get writes(): DavRequest[] {
    return this.requests.filter(({ method }) => !['PROPFIND', 'REPORT', 'GET'].includes(method));
  }

  async stop(): Promise<void> {
    this.#server?.closeAllConnections();
    await new Promise((resolve) => this.#server?.close(resolve) ?? resolve(undefined));
  }

  async start(port = 0): Promise<this> {
    const server = createServer((req, res) => {
      void (async () => {
        const chunks: Buffer[] = [];
        for await (const chunk of req) chunks.push(chunk as Buffer);
        const request: DavRequest = {
          method: req.method ?? 'GET',
          path: decodeURI(new URL(req.url ?? '/', 'http://localhost').pathname),
          headers: req.headers,
          body: Buffer.concat(chunks).toString('utf8'),
        };
        this.requests.push(request);
        const answer = this.intercept?.(request) ?? this.#answer(request);
        const body = answer.body ?? '';
        res.writeHead(answer.status, {
          ...(body === '' ? {} : { 'Content-Type': 'application/xml; charset=utf-8' }),
          ...answer.headers,
        });
        res.end(
          req.headers[ORIGINAL_HOST_HEADER] === undefined
            ? body.replaceAll(/https:\/\/p42-(caldav|contacts)\.icloud\.com:443\//g, this.url)
            : body,
        );
      })();
    });
    server.listen(port, '127.0.0.1');
    await once(server, 'listening');
    this.#server = server;
    this.url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/`;
    return this;
  }

  #answer(request: DavRequest): Answer {
    const expected = `Basic ${Buffer.from(`${APPLE_ID}:${PASSWORD}`).toString('base64')}`;
    if (request.headers.authorization !== expected) {
      return { status: 401, headers: { 'WWW-Authenticate': 'Basic realm="iCloud"' } };
    }
    const { method, path, body } = request;
    if (method === 'PROPFIND' && path === '/') return { status: 207, body: principalResponse };
    if (method === 'PROPFIND' && path === '/123456/principal/') {
      if (body.includes('addressbook-home-set')) return { status: 207, body: contactsHomeResponse };
      return {
        status: 207,
        body: body.includes('calendar-home-set') ? calendarHomeResponse : identity,
      };
    }
    if (path.startsWith(CALENDAR_HOME)) return this.#calendar(request);
    if (path.startsWith(CONTACTS_HOME)) return this.#contacts(request);
    return { status: 404 };
  }

  #calendar(request: DavRequest): Answer {
    const { method, path, body } = request;
    const token = `sync-${this.events.version}`;
    if (method === 'PROPFIND' && path === CALENDAR_HOME) {
      return { status: 207, body: calendarsResponseWith({ home: token, 'ABC-DEF': token }) };
    }
    if (method === 'PUT' || method === 'DELETE') {
      return this.events.write(request, path.slice(CALENDAR_HOME.length));
    }
    if (method !== 'REPORT') return { status: 404 };
    if (body.includes('sync-collection')) return this.#sync(request, token);
    const { data, etags } = this.events.select(
      CALENDAR_HOME,
      (href) =>
        href.startsWith(path) && (body.includes('calendar-query') || asksFor(body, escape(href))),
    );
    return { status: 207, body: eventsResponse(data, etags) };
  }

  /** What changed in one calendar since the token in the request (RFC 6578). */
  #sync({ path, body }: DavRequest, token: string): Answer {
    const since = Number(/sync-token>sync-(\d+)</.exec(body)?.[1] ?? NaN);
    if (Number.isNaN(since)) return { status: 403 };
    const inCalendar = (name: string) => `${CALENDAR_HOME}${name}`.startsWith(path);
    const changed = [...this.events.items].filter(([n, i]) => inCalendar(n) && i.version > since);
    const removed = [...this.events.removed].filter(([n, v]) => inCalendar(n) && v > since);
    return {
      status: 207,
      body: calendarMultistatus(
        changed
          .map(
            ([name, { etag }]) =>
              `<response><href>${CALENDAR_HOME}${escape(name)}</href><propstat><prop><getetag>${etag}</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
          )
          .join('') +
          removed
            .map(
              ([name]) =>
                `<response><href>${CALENDAR_HOME}${escape(name)}</href><status>HTTP/1.1 404 Not Found</status></response>`,
            )
            .join('') +
          `<sync-token>${token}</sync-token>`,
      ),
    };
  }

  #contacts(request: DavRequest): Answer {
    const { method, path, body } = request;
    if (method === 'PROPFIND' && path === CONTACTS_HOME) {
      return { status: 207, body: addressBooksResponse };
    }
    if (!path.startsWith(BOOK)) return { status: 404 };
    if (method === 'PROPFIND' && path === BOOK) {
      return { status: 207, body: membersResponse([...this.cards.items.keys()]) };
    }
    if (method === 'PUT') return this.cards.write(request, path.slice(BOOK.length));
    if (method !== 'REPORT') return { status: 404 };
    // Like iCloud, only multiget returns cards; an unfiltered addressbook-query gets none.
    if (!body.includes('addressbook-multiget')) return { status: 207, body: cardMultistatus('') };
    const { data, etags } = this.cards.select(BOOK, (href) => asksFor(body, escape(href)));
    return { status: 207, body: cardsResponse(data, etags) };
  }
}

/** Whether a multiget lists this path, whatever namespace prefix the client uses. */
const asksFor = (body: string, href: string) =>
  [...body.matchAll(/<(?:\w+:)?href>([^<]*)</g)].some(([, listed]) => listed?.trim() === href);

const identity = calendarMultistatus(
  `<response><href>/123456/principal/</href><propstat><prop><displayname>Alex Example</displayname><cal:calendar-user-address-set><href>mailto:other@example.com</href><href preferred="1">mailto:owner@example.com</href><href>/123456/principal/</href></cal:calendar-user-address-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
);

/** Contents to read: a calendar of each kind of event and a few contacts. */
export const sampleContents = (): Required<ICloudContents> => ({
  events: {
    'home/weekly.ics': fixture('ical/weekly-event.ics'),
    'home/allday.ics': fixture('ical/all-day-event.ics'),
    'home/floating.ics': fixture('ical/floating-event.ics'),
    'ABC-DEF/single.ics': fixture('ical/single-event.ics'),
    'ABC-DEF/utc.ics': fixture('ical/utc-event.ics'),
    'ABC-DEF/cancelled.ics': fixture('ical/cancelled-event.ics'),
    'ABC-DEF/orphan.ics': fixture('ical/orphan-occurrence.ics'),
  },
  cards: {
    'jane.vcf': fixture('vcard/jane.vcf'),
    'acme.vcf': fixture('vcard/acme.vcf'),
    'bob.vcf': fixture('vcard/bob.vcf'),
    'group.vcf': fixture('vcard/group.vcf'),
  },
});

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const icloud = new FakeICloud();
  icloud.reset(sampleContents());
  await icloud.start(8008);
  process.stdout.write(`${icloud.url} Apple ID ${APPLE_ID}, password ${PASSWORD}\n`);
}
