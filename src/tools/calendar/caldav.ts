import { XMLParser } from 'fast-xml-parser';
import type { AppleCredentials } from '../../auth/credentials.js';
import { SERVER_NAME, SERVER_VERSION } from '../../version.js';
import { toCalDavUtc } from './time.js';

export const ICLOUD_CALDAV_URL = 'https://caldav.icloud.com/';

/** Only these hosts ever see the caller's credentials, including after a redirect. */
const ICLOUD_HOST = /^([a-z0-9-]+\.)*icloud\.com$/i;
const MAX_REDIRECTS = 5;
const DEFAULT_TIMEOUT_MS = 30_000;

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
}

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
}

/** Parse a `207 Multi-Status` body into responses with their successful properties. */
export function parseMultistatus(body: string): DavResponse[] {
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
    responses.push({ href, props });
  }
  return responses;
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
  return match ? `#${match[1]!.toUpperCase()}` : null;
}

function toCollection(url: string, props: XmlNode): CalendarCollection | null {
  const resourceType = asNode(props.resourcetype);
  if (!resourceType || !('calendar' in resourceType)) return null;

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
    readOnly: privileges.length > 0 && !canWrite,
  };
}

function escapeXml(value: string): string {
  return value.replace(/[<>&'"]/g, (c) => `&#${c.charCodeAt(0)};`);
}

/**
 * A minimal, read-only CalDAV client for iCloud. Only PROPFIND and REPORT are ever sent.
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

  constructor(credentials: AppleCredentials, options: CalDavClientOptions = {}) {
    this.#credentials = credentials;
    this.#fetch = options.fetch ?? fetch;
    this.#baseUrl = options.baseUrl ?? ICLOUD_CALDAV_URL;
    this.#timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  /** The user's calendar home URL, discovered through the principal (RFC 6764 / 4791). */
  async calendarHome(): Promise<string> {
    if (this.#home !== undefined) return this.#home;

    const root = await this.#propfind(
      this.#baseUrl,
      0,
      `<d:propfind ${NS}><d:prop><d:current-user-principal/></d:prop></d:propfind>`,
    );
    const principalHref = firstHref(root.responses[0]?.props['current-user-principal']);
    if (principalHref === null) throw new CalDavError('iCloud did not return a CalDAV principal');
    const principalUrl = new URL(principalHref, root.url).href;

    const principal = await this.#propfind(
      principalUrl,
      0,
      `<d:propfind ${NS}><d:prop><c:calendar-home-set/></d:prop></d:propfind>`,
    );
    const homeHref = firstHref(principal.responses[0]?.props['calendar-home-set']);
    if (homeHref === null) throw new CalDavError('iCloud did not return a calendar home');

    const home = new URL(homeHref, principal.url);
    if (!home.pathname.endsWith('/')) home.pathname += '/';
    this.#home = home.href;
    return this.#home;
  }

  /** Every calendar collection in the home (not the inbox, outbox or notification collections). */
  async listCalendars(): Promise<CalendarCollection[]> {
    const home = await this.calendarHome();
    const result = await this.#propfind(
      home,
      1,
      `<d:propfind ${NS} xmlns:a="http://apple.com/ns/ical/">
  <d:prop>
    <d:resourcetype/>
    <d:displayname/>
    <d:current-user-privilege-set/>
    <c:calendar-description/>
    <c:calendar-timezone/>
    <c:supported-calendar-component-set/>
    <a:calendar-color/>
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
   */
  async queryEvents(calendarUrl: string, start: number, end: number): Promise<CalendarObject[]> {
    const body = `<c:calendar-query ${NS}>
  <d:prop><d:getetag/><c:calendar-data/></d:prop>
  <c:filter>
    <c:comp-filter name="VCALENDAR">
      <c:comp-filter name="VEVENT">
        <c:time-range start="${toCalDavUtc(start)}" end="${toCalDavUtc(end)}"/>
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
    const body = `<c:calendar-multiget ${NS}>
  <d:prop><d:getetag/><c:calendar-data/></d:prop>
  <d:href>${escapeXml(new URL(objectUrl).pathname)}</d:href>
</c:calendar-multiget>`;
    const result = await this.#send('REPORT', parent, body, 1);
    const [object] = this.#objects(result.url, parseMultistatus(result.body));
    return object ?? null;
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

  async #send(
    method: 'PROPFIND' | 'REPORT',
    url: string,
    body: string,
    depth: 0 | 1,
  ): Promise<{ url: string; body: string }> {
    let target = url;
    for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
      assertICloudUrl(target);
      let response: Response;
      try {
        response = await this.#fetch(target, {
          method,
          redirect: 'manual',
          signal: AbortSignal.timeout(this.#timeoutMs),
          headers: {
            Authorization: this.#authorization(),
            Depth: String(depth),
            'Content-Type': 'application/xml; charset=utf-8',
            Accept: 'application/xml, text/xml',
            'User-Agent': `${SERVER_NAME}/${SERVER_VERSION}`,
          },
          body,
        });
      } catch (error) {
        const reason =
          error instanceof Error && error.name === 'TimeoutError' ? 'timed out' : 'failed';
        throw new CalDavError(`Request to iCloud Calendar ${reason}`);
      }

      if (response.status >= 300 && response.status < 400) {
        const location = response.headers.get('location');
        await response.body?.cancel();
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
      if (response.status !== 207 && response.status !== 200) {
        await response.body?.cancel();
        throw new CalDavError(`iCloud Calendar returned HTTP ${response.status}`, response.status);
      }
      return { url: target, body: await response.text() };
    }
    throw new CalDavError('Too many redirects from iCloud Calendar');
  }

  #authorization(): string {
    const pair = `${this.#credentials.appleId}:${this.#credentials.appPassword}`;
    return `Basic ${Buffer.from(pair, 'utf8').toString('base64')}`;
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
