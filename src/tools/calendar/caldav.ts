import { XMLParser } from 'fast-xml-parser';
import { assertWithinLimit } from '../attachment/content.js';
import type { AppleCredentials } from '../../auth/credentials.js';
import { SERVER_NAME, SERVER_VERSION } from '../../version.js';
import { FeedUrl } from './feed.js';
import { toCalDavUtc } from './time.js';

export const ICLOUD_CALDAV_URL = 'https://caldav.icloud.com/';

/** Only these hosts ever see the caller's credentials, including after a redirect. */
const ICLOUD_HOST = /^([a-z0-9-]+\.)*icloud\.com$/i;
const MAX_REDIRECTS = 5;
const DEFAULT_TIMEOUT_MS = 30_000;
/** The most two time zones' clocks can differ: UTC+14 against UTC-12. */
const MAX_ZONE_DIFFERENCE_MS = 26 * 60 * 60 * 1000;

export type FetchFn = typeof fetch;

/** iCloud answered with a status we can't use. `status` 401 means the credentials were rejected. */
export class CalDavError extends Error {
  constructor(
    message: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = 'CalDavError';
  }

  get isAuthFailure(): boolean {
    return this.status === 401;
  }
}

/**
 * A PUT or DELETE was sent but iCloud never said whether it worked (a timeout, a dropped
 * connection or a 5xx). It may have been applied, so it must not read as a plain failure.
 */
export class UnconfirmedWriteError extends CalDavError {
  override name = 'UnconfirmedWriteError';
}

const unconfirmed = (what: string) =>
  `${what}; the change may or may not have been saved. Check the event with ` +
  'calendar_get_event before trying again.';

/** A calendar collection under the user's calendar home. */
export interface CalendarCollection {
  /** Absolute URL of the collection (ends with `/`). */
  url: string;
  displayName: string | null;
  description: string | null;
  /** `#RRGGBB` (iCloud sends `#RRGGBBAA`; the alpha is dropped). */
  color: string | null;
  /** IANA zone the calendar defaults to, from its `calendar-timezone` VTIMEZONE. */
  timeZone: string | null;
  /** Component types the calendar holds, e.g. `VEVENT`, `VTODO`. */
  components: string[];
  /** Whether the user can only read it (shared or subscribed calendars). */
  readOnly: boolean;
  /**
   * A subscribed (webcal) calendar: iCloud keeps only a link to an iCalendar feed, not events,
   * so its events come from fetching the feed. Null for a normal calendar.
   */
  subscription: { feed: FeedUrl | null } | null;
  /** RFC 6578 sync token: changes whenever anything in the collection changes. */
  syncToken: string | null;
}

/** The signed-in user's principal, as iCloud describes it. */
export interface PrincipalInfo {
  displayName: string | null;
  /** Addresses from `calendar-user-address-set`, `mailto:` stripped, preferred one first. */
  emails: string[];
}

/** What changed in a collection since a sync token (RFC 6578 sync-collection). */
export type SyncResult =
  { expired: false; token: string; changed: string[]; removed: string[] } | { expired: true };

/** One `.ics` resource from a calendar. */
export interface CalendarObject {
  url: string;
  etag: string | null;
  data: string;
}

export interface CalDavClientOptions {
  fetch?: FetchFn;
  baseUrl?: string;
  timeoutMs?: number;
}

const NS = 'xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"';

const xml = new XMLParser({
  removeNSPrefix: true,
  ignoreAttributes: false,
  attributeNamePrefix: '@_',
  parseTagValue: false,
  parseAttributeValue: false,
  trimValues: true,
  isArray: (name) => ['response', 'propstat', 'comp', 'privilege', 'href'].includes(name),
});

type XmlNode = Record<string, unknown>;

const asNode = (value: unknown): XmlNode | undefined =>
  typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as XmlNode)
    : undefined;

const asArray = (value: unknown): unknown[] =>
  value === undefined || value === null ? [] : Array.isArray(value) ? value : [value];

/** Text content of an element, whether the parser gave us a string or `{ '#text': ... }`. */
function text(value: unknown): string | null {
  if (typeof value === 'string') return value;
  if (typeof value === 'number') return String(value);
  const node = asNode(value);
  if (node && '#text' in node) return text(node['#text']);
  return null;
}

function firstHref(value: unknown): string | null {
  const node = asNode(value);
  if (!node) return null;
  return text(asArray(node.href)[0]);
}

interface DavResponse {
  href: string;
  /** Properties from the `200 OK` propstat only. */
  props: XmlNode;
  /** Response-level status code (sync-collection uses 404 for removed members), if any. */
  status: number | null;
}

const statusCode = (value: unknown): number | null => {
  const match = /^HTTP\/\d(?:\.\d)?\s+(\d{3})/.exec(text(value) ?? '');
  return match ? Number(match[1]) : null;
};

/** Parse a `207 Multi-Status` body into responses with their successful properties. */
export function parseMultistatus(body: string): DavResponse[] {
  return parseMultistatusRoot(body).responses;
}

function parseMultistatusRoot(body: string): {
  responses: DavResponse[];
  syncToken: string | null;
} {
  const document = asNode(xml.parse(body));
  if (!document || !('multistatus' in document)) {
    throw new CalDavError('iCloud returned an unexpected CalDAV response');
  }
  // An empty <multistatus/> parses to an empty string.
  const root = asNode(document.multistatus) ?? {};
  const responses: DavResponse[] = [];
  for (const raw of asArray(root.response)) {
    const response = asNode(raw);
    const href = response ? text(asArray(response.href)[0]) : null;
    if (!response || href === null) continue;
    const props: XmlNode = {};
    for (const rawPropstat of asArray(response.propstat)) {
      const propstat = asNode(rawPropstat);
      if (!propstat || !/\s200\s/.test(` ${text(propstat.status) ?? ''} `)) continue;
      Object.assign(props, asNode(propstat.prop) ?? {});
    }
    responses.push({ href, props, status: statusCode(response.status) });
  }
  return { responses, syncToken: text(root['sync-token']) };
}

/** Pull `X-WR-TIMEZONE` or the first `TZID` out of a `calendar-timezone` VCALENDAR. */
function timeZoneFromVtimezone(ics: string | null): string | null {
  if (!ics) return null;
  const match = /^X-WR-TIMEZONE:(.+)$/m.exec(ics) ?? /^TZID[^:]*:(.+)$/m.exec(ics);
  return match?.[1]?.trim() ?? null;
}

function normaliseColor(value: string | null): string | null {
  if (!value) return null;
  const match = /^#?([0-9a-f]{6})(?:[0-9a-f]{2})?$/i.exec(value.trim());
  const hex = match?.[1];
  return hex === undefined ? null : `#${hex.toUpperCase()}`;
}

function toCollection(url: string, props: XmlNode): CalendarCollection | null {
  const resourceType = asNode(props.resourcetype);
  if (!resourceType) return null;
  // CalendarServer marks a subscription as {http://calendarserver.org/ns/}subscribed, with the
  // feed URL in {http://calendarserver.org/ns/}source.
  const subscribed = 'subscribed' in resourceType;
  if (!subscribed && !('calendar' in resourceType)) return null;

  const components = asArray(asNode(props['supported-calendar-component-set'])?.comp)
    .map((c) => asNode(c)?.['@_name'])
    .filter((n): n is string => typeof n === 'string')
    .map((n) => n.toUpperCase());

  const privileges = asArray(asNode(props['current-user-privilege-set'])?.privilege).flatMap((p) =>
    Object.keys(asNode(p) ?? {}),
  );
  const canWrite = privileges.some((p) => ['write', 'write-content', 'all'].includes(p));

  return {
    url,
    displayName: text(props.displayname),
    description: text(props['calendar-description']),
    color: normaliseColor(text(props['calendar-color'])),
    timeZone: timeZoneFromVtimezone(text(props['calendar-timezone'])),
    components,
    readOnly: subscribed || (privileges.length > 0 && !canWrite),
    subscription: subscribed ? { feed: subscriptionFeed(props.source) } : null,
    syncToken: subscribed ? null : text(props['sync-token']),
  };
}

function subscriptionFeed(source: unknown): FeedUrl | null {
  const href = firstHref(source) ?? text(source);
  return href && href.trim() !== '' ? new FeedUrl(href.trim()) : null;
}

function escapeXml(value: string): string {
  return value.replace(/[<>&'"]/g, (c) => `&#${c.charCodeAt(0)};`);
}

const STALE_EVENT =
  'The event changed in iCloud since the preview, so nothing was written. Call the tool ' +
  'again without confirmToken for a new preview.';

/**
 * A minimal CalDAV client for iCloud. Reads send only PROPFIND and REPORT. The two write methods
 * (`putObject`, `deleteObject`) send PUT or DELETE on one event resource inside the user's own
 * calendar home, always conditional on its ETag, and are called only from a confirmed write.
 *
 * Credentials go only to `*.icloud.com` over HTTPS; redirects are followed by hand so that holds
 * for every hop.
 */
export class CalDavClient {
  readonly #credentials: AppleCredentials;
  readonly #fetch: FetchFn;
  readonly #baseUrl: string;
  readonly #timeoutMs: number;
  #home: string | undefined;
  #principal: string | undefined;

  constructor(credentials: AppleCredentials, options: CalDavClientOptions = {}) {
    this.#credentials = credentials;
    this.#fetch = options.fetch ?? fetch;
    this.#baseUrl = options.baseUrl ?? ICLOUD_CALDAV_URL;
    this.#timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  /** The signed-in user's principal URL (RFC 5397 `current-user-principal`). */
  async principalUrl(): Promise<string> {
    if (this.#principal !== undefined) return this.#principal;
    const root = await this.#propfind(
      this.#baseUrl,
      0,
      `<d:propfind ${NS}><d:prop><d:current-user-principal/></d:prop></d:propfind>`,
    );
    const principalHref = firstHref(root.responses[0]?.props['current-user-principal']);
    if (principalHref === null) throw new CalDavError('iCloud did not return a DAV principal');
    this.#principal = new URL(principalHref, root.url).href;
    return this.#principal;
  }

  /** The user's calendar home URL, discovered through the principal (RFC 6764 / 4791). */
  async calendarHome(): Promise<string> {
    this.#home ??= await this.#homeSet(
      `<d:propfind ${NS}><d:prop><c:calendar-home-set/></d:prop></d:propfind>`,
      'calendar-home-set',
      'iCloud did not return a calendar home',
    );
    return this.#home;
  }

  /** Display name and email addresses of the signed-in user, from the CalDAV principal. */
  async principalInfo(): Promise<PrincipalInfo> {
    const principalUrl = await this.principalUrl();
    const result = await this.#propfind(
      principalUrl,
      0,
      `<d:propfind ${NS}><d:prop><d:displayname/><c:calendar-user-address-set/></d:prop></d:propfind>`,
    );
    const props = result.responses[0]?.props ?? {};
    const hrefs = asArray(asNode(props['calendar-user-address-set'])?.href);
    const preferred = (h: unknown) => asNode(h)?.['@_preferred'] === '1';
    const emails = [...hrefs.filter(preferred), ...hrefs.filter((h) => !preferred(h))]
      .map(text)
      .filter((h): h is string => h !== null && /^mailto:/i.test(h))
      .map((h) => h.replace(/^mailto:/i, ''));
    return { displayName: text(props.displayname), emails: [...new Set(emails)] };
  }

  async #homeSet(body: string, prop: string, missing: string): Promise<string> {
    const principal = await this.#propfind(await this.principalUrl(), 0, body);
    const homeHref = firstHref(principal.responses[0]?.props[prop]);
    if (homeHref === null) throw new CalDavError(missing);
    const home = new URL(homeHref, principal.url);
    if (!home.pathname.endsWith('/')) home.pathname += '/';
    return home.href;
  }

  /** Every calendar collection in the home (not the inbox, outbox or notification collections). */
  async listCalendars(): Promise<CalendarCollection[]> {
    const home = await this.calendarHome();
    const result = await this.#propfind(
      home,
      1,
      `<d:propfind ${NS} xmlns:a="http://apple.com/ns/ical/" xmlns:cs="http://calendarserver.org/ns/">
  <d:prop>
    <d:resourcetype/>
    <d:displayname/>
    <d:current-user-privilege-set/>
    <c:calendar-description/>
    <c:calendar-timezone/>
    <c:supported-calendar-component-set/>
    <a:calendar-color/>
    <d:sync-token/>
    <cs:source/>
  </d:prop>
</d:propfind>`,
    );
    const calendars: CalendarCollection[] = [];
    for (const response of result.responses) {
      const url = new URL(response.href, result.url).href;
      if (url === home) continue;
      const calendar = toCollection(url, response.props);
      if (calendar) calendars.push(calendar);
    }
    return calendars;
  }

  /**
   * Every VEVENT resource in `calendarUrl` with at least one instance overlapping `[start, end)`
   * (RFC 4791 calendar-query with a time-range filter). Recurring events come back once, unexpanded.
   *
   * The server places all-day and floating events in a zone of its own choosing (the calendar's, by
   * RFC 4791 section 7.3), which may not be the caller's. So the filter is wider than the range, and
   * events just outside it come back too: callers filter by their own zone (`expandEvents` does).
   */
  async queryEvents(calendarUrl: string, start: number, end: number): Promise<CalendarObject[]> {
    const from = toCalDavUtc(start - MAX_ZONE_DIFFERENCE_MS);
    const to = toCalDavUtc(end + MAX_ZONE_DIFFERENCE_MS);
    const body = `<c:calendar-query ${NS}>
  <d:prop><d:getetag/><c:calendar-data/></d:prop>
  <c:filter>
    <c:comp-filter name="VCALENDAR">
      <c:comp-filter name="VEVENT">
        <c:time-range start="${from}" end="${to}"/>
      </c:comp-filter>
    </c:comp-filter>
  </c:filter>
</c:calendar-query>`;
    const result = await this.#send('REPORT', calendarUrl, body, 1);
    return this.#objects(result.url, parseMultistatus(result.body));
  }

  /** One calendar object, or `null` if it doesn't exist. */
  async getObject(objectUrl: string): Promise<CalendarObject | null> {
    const parent = objectUrl.slice(0, objectUrl.lastIndexOf('/') + 1);
    const [object] = await this.multiget(parent, [objectUrl]);
    return object ?? null;
  }

  /** Several objects from one calendar in a single calendar-multiget REPORT. */
  async multiget(calendarUrl: string, objectUrls: string[]): Promise<CalendarObject[]> {
    if (objectUrls.length === 0) return [];
    const hrefs = objectUrls
      .map((url) => `<d:href>${escapeXml(new URL(url).pathname)}</d:href>`)
      .join('\n  ');
    const body = `<c:calendar-multiget ${NS}>
  <d:prop><d:getetag/><c:calendar-data/></d:prop>
  ${hrefs}
</c:calendar-multiget>`;
    const result = await this.#send('REPORT', calendarUrl, body, 1);
    return this.#objects(result.url, parseMultistatus(result.body));
  }

  /**
   * Members of `collectionUrl` added, changed or removed since `token` (RFC 6578). Returns
   * `{ expired: true }` when iCloud no longer accepts the token, so the caller can start over.
   */
  async syncCollection(collectionUrl: string, token: string): Promise<SyncResult> {
    const body = `<d:sync-collection ${NS}>
  <d:sync-token>${escapeXml(token)}</d:sync-token>
  <d:sync-level>1</d:sync-level>
  <d:prop><d:getetag/></d:prop>
</d:sync-collection>`;
    let result: { url: string; body: string };
    try {
      result = await this.#send('REPORT', collectionUrl, body, 1);
    } catch (error) {
      // RFC 6578 3.2: an invalid or expired token is a 403 or 409 (DAV:valid-sync-token).
      if (error instanceof CalDavError && (error.status === 403 || error.status === 409)) {
        return { expired: true };
      }
      throw error;
    }
    const { responses, syncToken } = parseMultistatusRoot(result.body);
    if (syncToken === null) throw new CalDavError('iCloud did not return a new sync token');
    const changed: string[] = [];
    const removed: string[] = [];
    const collection = new URL(collectionUrl).href;
    for (const response of responses) {
      const url = new URL(response.href, result.url).href;
      if (url === collection) continue;
      (response.status === 404 ? removed : changed).push(url);
    }
    return { expired: false, token: syncToken, changed, removed };
  }

  #objects(baseUrl: string, responses: DavResponse[]): CalendarObject[] {
    return responses.flatMap((response) => {
      const data = text(response.props['calendar-data']);
      if (!data) return [];
      return [
        {
          url: new URL(response.href, baseUrl).href,
          etag: text(response.props.getetag),
          data,
        },
      ];
    });
  }

  async #propfind(url: string, depth: 0 | 1, body: string) {
    const result = await this.#send('PROPFIND', url, body, depth);
    return { url: result.url, responses: parseMultistatus(result.body) };
  }

  /**
   * Write one event resource: create it (`If-None-Match: *`, so an existing one is never
   * overwritten) or replace the version the preview read (`If-Match`). Only called from a
   * confirmed write, and only for `<home>/<calendar>/<resource>`.
   */
  async putObject(
    objectUrl: string,
    ics: string,
    precondition: { create: true } | { etag: string },
  ): Promise<{ etag: string | null }> {
    await this.#assertOwnResource(objectUrl);
    const result = await this.#request('PUT', objectUrl, {
      headers: {
        'Content-Type': 'text/calendar; charset=utf-8',
        ...('create' in precondition
          ? { 'If-None-Match': '*' }
          : { 'If-Match': precondition.etag }),
      },
      body: ics,
      ok: [200, 201, 204],
      write: true,
      preconditionFailed:
        'create' in precondition
          ? 'An event with this id already exists in iCloud, so nothing was written. Call the ' +
            'tool again without confirmToken for a new preview.'
          : STALE_EVENT,
    });
    return { etag: result.etag };
  }

  /** Delete one event resource, only if it is still the version the preview read. */
  async deleteObject(objectUrl: string, etag: string): Promise<void> {
    await this.#assertOwnResource(objectUrl);
    await this.#request('DELETE', objectUrl, {
      headers: { 'If-Match': etag },
      ok: [200, 204],
      write: true,
      preconditionFailed: STALE_EVENT,
    });
  }

  /** Writes only ever touch a single resource directly inside one of the user's calendars. */
  async #assertOwnResource(objectUrl: string): Promise<void> {
    const home = await this.calendarHome();
    const rest = objectUrl.startsWith(home) ? objectUrl.slice(home.length) : null;
    if (rest === null || !/^[^/?#]+\/[^/?#]+$/.test(rest) || /(^|\/)\.\.?(\/|$)/.test(rest)) {
      throw new CalDavError('Refusing to write outside your own calendars');
    }
  }

  async #send(
    method: 'PROPFIND' | 'REPORT',
    url: string,
    body: string,
    depth: 0 | 1,
  ): Promise<{ url: string; body: string }> {
    const result = await this.#request(method, url, {
      headers: {
        Depth: String(depth),
        'Content-Type': 'application/xml; charset=utf-8',
        Accept: 'application/xml, text/xml',
      },
      body,
      ok: [200, 207],
    });
    return { url: result.url, body: result.body };
  }

  async #request(
    method: 'PROPFIND' | 'REPORT' | 'PUT' | 'DELETE',
    url: string,
    options: RequestOptions,
  ): Promise<{ url: string; body: string; etag: string | null }> {
    const { url: final, response } = await this.#exchange(method, url, options);
    const etag = response.headers.get('etag');
    if (options.write) {
      // The status already says it was saved: a body that stalls or breaks must not undo that.
      await response.body?.cancel().catch(() => undefined);
      return { url: final, body: '', etag };
    }
    return { url: final, body: await response.text(), etag };
  }

  /**
   * Download a managed (RFC 8607) attachment of one of the user's own events with GET. The URL
   * comes from the event, so it is held to the same rule as every request: credentials only go to
   * `*.icloud.com` over HTTPS. A redirect to Apple's content host (`*.icloud-content.com`) is
   * followed without credentials. Refuses anything over `maxBytes`.
   */
  async getAttachment(
    url: string,
    maxBytes: number,
  ): Promise<{ data: Buffer; contentType: string | null }> {
    const { response } = await this.#exchange('GET', url, {
      headers: { Accept: '*/*' },
      ok: [200],
      contentHost: true,
    });
    const declared = Number(response.headers.get('content-length'));
    if (Number.isFinite(declared) && declared > maxBytes) {
      await response.body?.cancel();
      assertWithinLimit(declared, maxBytes); // throws
    }
    const chunks: Buffer[] = [];
    let length = 0;
    if (response.body) {
      for await (const chunk of response.body) {
        const buffer = Buffer.from(chunk as Uint8Array);
        length += buffer.length;
        // Leaving the loop by throwing cancels the stream.
        assertWithinLimit(length, maxBytes);
        chunks.push(buffer);
      }
    }
    return {
      data: Buffer.concat(chunks),
      contentType: response.headers.get('content-type'),
    };
  }

  /** Send one request, following redirects by hand; resolves with a response whose status is ok. */
  async #exchange(
    method: 'PROPFIND' | 'REPORT' | 'PUT' | 'DELETE' | 'GET',
    url: string,
    options: RequestOptions,
  ): Promise<{ url: string; response: Response }> {
    let target = url;
    let credentialed = true;
    for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
      // After a hop to Apple's content host, credentials are never sent again.
      if (credentialed && !(options.contentHost && hop > 0 && isContentHost(target))) {
        assertICloudUrl(target);
      } else {
        credentialed = false;
        assertContentUrl(target);
      }
      let response: Response;
      try {
        response = await this.#fetch(target, {
          method,
          redirect: 'manual',
          signal: AbortSignal.timeout(this.#timeoutMs),
          headers: {
            ...(credentialed ? { Authorization: this.#authorization() } : {}),
            'User-Agent': `${SERVER_NAME}/${SERVER_VERSION}`,
            ...options.headers,
          },
          body: options.body,
        });
      } catch (error) {
        const reason =
          error instanceof Error && error.name === 'TimeoutError' ? 'timed out' : 'failed';
        const what = `Request to iCloud Calendar ${reason}`;
        throw options.write ? new UnconfirmedWriteError(unconfirmed(what)) : new CalDavError(what);
      }

      if (response.status >= 300 && response.status < 400) {
        const location = response.headers.get('location');
        await response.body?.cancel();
        if (options.write) {
          throw new CalDavError(
            'iCloud redirected the change, so nothing was written',
            response.status,
          );
        }
        if (!location) throw new CalDavError('iCloud sent a redirect without a location');
        target = new URL(location, target).href;
        continue;
      }
      if (response.status === 401) {
        await response.body?.cancel();
        throw new CalDavError('iCloud rejected the Apple ID or app-specific password', 401);
      }
      if (response.status === 404) {
        await response.body?.cancel();
        throw new CalDavError('Not found in iCloud Calendar', 404);
      }
      if (response.status === 412) {
        await response.body?.cancel();
        throw new CalDavError(options.preconditionFailed ?? STALE_EVENT, 412);
      }
      if (!options.ok.includes(response.status)) {
        await response.body?.cancel();
        const what = `iCloud Calendar returned HTTP ${response.status}`;
        throw options.write && response.status >= 500
          ? new UnconfirmedWriteError(unconfirmed(what), response.status)
          : new CalDavError(what, response.status);
      }
      return { url: target, response };
    }
    throw new CalDavError('Too many redirects from iCloud Calendar');
  }

  #authorization(): string {
    const pair = `${this.#credentials.appleId}:${this.#credentials.appPassword}`;
    return `Basic ${Buffer.from(pair, 'utf8').toString('base64')}`;
  }
}

interface RequestOptions {
  headers: Record<string, string>;
  body?: string;
  ok: number[];
  /**
   * A PUT or DELETE. Redirects are refused, not followed: `#assertOwnResource` checked only
   * the original URL, and a hop could point the write at another resource.
   */
  write?: boolean;
  preconditionFailed?: string;
  /** A GET that may be redirected to Apple's content host, which then gets no credentials. */
  contentHost?: boolean;
}

/** Apple's host for iCloud file content, reached by redirect from iCloud with a signed URL. */
const CONTENT_HOST = /^([a-z0-9-]+\.)*icloud-content\.com$/i;

function isContentHost(url: string): boolean {
  try {
    return CONTENT_HOST.test(new URL(url).hostname);
  } catch {
    return false;
  }
}

/** A redirect off iCloud is only followed to Apple's content host, over HTTPS. */
function assertContentUrl(url: string): void {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new CalDavError('Refusing to follow a redirect to an invalid URL');
  }
  if (parsed.protocol !== 'https:' || !CONTENT_HOST.test(parsed.hostname)) {
    throw new CalDavError(`Refusing to follow a redirect to ${parsed.protocol}//${parsed.host}`);
  }
}

/** Refuse to send credentials anywhere but iCloud over HTTPS. */
export function assertICloudUrl(url: string): void {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new CalDavError('Refusing to contact an invalid URL');
  }
  if (parsed.protocol !== 'https:' || !ICLOUD_HOST.test(parsed.hostname)) {
    throw new CalDavError(`Refusing to send credentials to ${parsed.protocol}//${parsed.host}`);
  }
}
