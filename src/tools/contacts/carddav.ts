import { XMLParser } from 'fast-xml-parser';
import type { AppleCredentials } from '../../auth/credentials.js';
import { SERVER_NAME, SERVER_VERSION } from '../../version.js';

export const ICLOUD_CARDDAV_URL = 'https://contacts.icloud.com/';

/** Only these hosts ever see the caller's credentials, including after a redirect. */
const ICLOUD_HOST = /^([a-z0-9-]+\.)*icloud\.com$/i;
const MAX_REDIRECTS = 5;
const DEFAULT_TIMEOUT_MS = 30_000;

export type FetchFn = typeof fetch;

/** iCloud answered with a status we can't use. `status` 401 means the credentials were rejected. */
export class CardDavError extends Error {
  constructor(
    message: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = 'CardDavError';
  }

  get isAuthFailure(): boolean {
    return this.status === 401;
  }
}

/** An address book collection under the user's address book home. */
export interface AddressBook {
  /** Absolute URL of the collection (ends with `/`). */
  url: string;
  displayName: string | null;
}

/** One `.vcf` resource from an address book. */
export interface VCardObject {
  url: string;
  etag: string | null;
  data: string;
}

export interface CardDavClientOptions {
  fetch?: FetchFn;
  baseUrl?: string;
  timeoutMs?: number;
}

const NS = 'xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav"';

const xml = new XMLParser({
  removeNSPrefix: true,
  ignoreAttributes: true,
  parseTagValue: false,
  trimValues: true,
  isArray: (name) => ['response', 'propstat', 'href'].includes(name),
});

type XmlNode = Record<string, unknown>;

const asNode = (value: unknown): XmlNode | undefined =>
  typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as XmlNode)
    : undefined;

const asArray = (value: unknown): unknown[] =>
  value === undefined || value === null ? [] : Array.isArray(value) ? value : [value];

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
    throw new CardDavError('iCloud returned an unexpected CardDAV response');
  }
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

function escapeXml(value: string): string {
  return value.replace(/[<>&'"]/g, (c) => `&#${c.charCodeAt(0)};`);
}

/**
 * A minimal, read-only CardDAV client for iCloud Contacts. Only PROPFIND and REPORT are ever sent.
 *
 * Credentials go only to `*.icloud.com` over HTTPS; redirects are followed by hand so that holds
 * for every hop.
 */
export class CardDavClient {
  readonly #credentials: AppleCredentials;
  readonly #fetch: FetchFn;
  readonly #baseUrl: string;
  readonly #timeoutMs: number;
  #home: string | undefined;

  constructor(credentials: AppleCredentials, options: CardDavClientOptions = {}) {
    this.#credentials = credentials;
    this.#fetch = options.fetch ?? fetch;
    this.#baseUrl = options.baseUrl ?? ICLOUD_CARDDAV_URL;
    this.#timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  /** The user's address book home URL, discovered through the principal (RFC 6764 / 6352). */
  async addressBookHome(): Promise<string> {
    if (this.#home !== undefined) return this.#home;

    const root = await this.#propfind(
      this.#baseUrl,
      0,
      `<d:propfind ${NS}><d:prop><d:current-user-principal/></d:prop></d:propfind>`,
    );
    const principalHref = firstHref(root.responses[0]?.props['current-user-principal']);
    if (principalHref === null) throw new CardDavError('iCloud did not return a CardDAV principal');
    const principalUrl = new URL(principalHref, root.url).href;

    const principal = await this.#propfind(
      principalUrl,
      0,
      `<d:propfind ${NS}><d:prop><card:addressbook-home-set/></d:prop></d:propfind>`,
    );
    const homeHref = firstHref(principal.responses[0]?.props['addressbook-home-set']);
    if (homeHref === null) throw new CardDavError('iCloud did not return an address book home');

    const home = new URL(homeHref, principal.url);
    if (!home.pathname.endsWith('/')) home.pathname += '/';
    this.#home = home.href;
    return this.#home;
  }

  /** Every address book collection in the home. iCloud has one, named `card`. */
  async listAddressBooks(): Promise<AddressBook[]> {
    const home = await this.addressBookHome();
    const result = await this.#propfind(
      home,
      1,
      `<d:propfind ${NS}><d:prop><d:resourcetype/><d:displayname/></d:prop></d:propfind>`,
    );
    const books: AddressBook[] = [];
    for (const response of result.responses) {
      const url = new URL(response.href, result.url);
      if (!url.pathname.endsWith('/')) url.pathname += '/';
      if (url.href === home) continue;
      const resourceType = asNode(response.props.resourcetype);
      if (!resourceType || !('addressbook' in resourceType)) continue;
      books.push({ url: url.href, displayName: text(response.props.displayname) });
    }
    return books;
  }

  /**
   * Every vCard in an address book (RFC 6352 addressbook-query with no filter). Matching is done
   * by the caller, since iCloud's support for server-side text-match filters is not documented.
   */
  async listCards(addressBookUrl: string): Promise<VCardObject[]> {
    const body = `<card:addressbook-query ${NS}>
  <d:prop><d:getetag/><card:address-data/></d:prop>
</card:addressbook-query>`;
    const result = await this.#send('REPORT', addressBookUrl, body, 1);
    return this.#objects(result.url, parseMultistatus(result.body));
  }

  /** One vCard, or `null` if it doesn't exist. */
  async getCard(cardUrl: string): Promise<VCardObject | null> {
    const parent = cardUrl.slice(0, cardUrl.lastIndexOf('/') + 1);
    const body = `<card:addressbook-multiget ${NS}>
  <d:prop><d:getetag/><card:address-data/></d:prop>
  <d:href>${escapeXml(new URL(cardUrl).pathname)}</d:href>
</card:addressbook-multiget>`;
    const result = await this.#send('REPORT', parent, body, 1);
    const [object] = this.#objects(result.url, parseMultistatus(result.body));
    return object ?? null;
  }

  #objects(baseUrl: string, responses: DavResponse[]): VCardObject[] {
    return responses.flatMap((response) => {
      const data = text(response.props['address-data']);
      if (!data) return [];
      return [
        { url: new URL(response.href, baseUrl).href, etag: text(response.props.getetag), data },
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
        throw new CardDavError(`Request to iCloud Contacts ${reason}`);
      }

      if (response.status >= 300 && response.status < 400) {
        const location = response.headers.get('location');
        await response.body?.cancel();
        if (!location) throw new CardDavError('iCloud sent a redirect without a location');
        target = new URL(location, target).href;
        continue;
      }
      if (response.status === 401) {
        await response.body?.cancel();
        throw new CardDavError('iCloud rejected the Apple ID or app-specific password', 401);
      }
      if (response.status === 404) {
        await response.body?.cancel();
        throw new CardDavError('Not found in iCloud Contacts', 404);
      }
      if (response.status !== 207 && response.status !== 200) {
        await response.body?.cancel();
        throw new CardDavError(`iCloud Contacts returned HTTP ${response.status}`, response.status);
      }
      return { url: target, body: await response.text() };
    }
    throw new CardDavError('Too many redirects from iCloud Contacts');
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
    throw new CardDavError('Refusing to contact an invalid URL');
  }
  if (parsed.protocol !== 'https:' || !ICLOUD_HOST.test(parsed.hostname)) {
    throw new CardDavError(`Refusing to send credentials to ${parsed.protocol}//${parsed.host}`);
  }
}
