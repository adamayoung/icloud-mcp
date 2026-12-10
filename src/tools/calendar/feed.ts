import { lookup as dnsLookup, type LookupAddress } from 'node:dns';
import type { IncomingMessage } from 'node:http';
import { request } from 'node:https';
import { BlockList, isIP } from 'node:net';
import { inspect } from 'node:util';
import { SERVER_NAME, SERVER_VERSION } from '../../version.js';

/**
 * Fetching the iCalendar feed behind a subscribed calendar (webcal://, e.g. a Google Calendar
 * "secret address in iCal format").
 *
 * The feed URL usually carries a secret token, so it is wrapped in `FeedUrl` (redacted in JSON,
 * inspect and string interpolation) and never appears in results, errors or logs. The fetch never
 * sends the caller's Apple credentials, only goes over HTTPS, refuses private, loopback and
 * link-local addresses on every hop (checked at connect time, so DNS rebinding can't slip past),
 * follows at most a few redirects and is bounded in size and time.
 */

const REDACTED = '[REDACTED]';
const MAX_REDIRECTS = 5;
export const FEED_TIMEOUT_MS = 20_000;
export const FEED_MAX_BYTES = 20 * 1024 * 1024;

/** The URL of a subscribed calendar's feed. Read `.href` only to fetch it. */
export class FeedUrl {
  readonly #href: string;

  constructor(href: string) {
    this.#href = href;
    Object.freeze(this);
  }

  get href(): string {
    return this.#href;
  }

  toJSON(): string {
    return REDACTED;
  }

  toString(): string {
    return `FeedUrl(${REDACTED})`;
  }

  [inspect.custom](): string {
    return this.toString();
  }
}

/** A feed could not be fetched or used. Messages never include the URL. */
export class FeedError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'FeedError';
  }
}

/** Fetches a feed and returns its text. Injected in tests. */
export type FeedFetcher = (url: FeedUrl) => Promise<string>;

/**
 * `webcal://`, `webcals://` and `http://` become `https://`; anything else but `https://` is
 * refused. Returns `null` for an unusable URL.
 */
export function normaliseFeedUrl(raw: string): URL | null {
  let url: URL;
  try {
    url = new URL(raw.trim());
  } catch {
    return null;
  }
  if (['webcal:', 'webcals:', 'http:'].includes(url.protocol)) {
    // URL won't switch a special scheme to https in place, so rebuild it.
    try {
      url = new URL(`https:${url.href.slice(url.protocol.length)}`);
    } catch {
      return null;
    }
  }
  if (url.protocol !== 'https:' || url.hostname === '') return null;
  return url;
}

const blocked = new BlockList();
for (const [network, prefix] of [
  ['0.0.0.0', 8],
  ['10.0.0.0', 8],
  ['100.64.0.0', 10],
  ['127.0.0.0', 8],
  ['169.254.0.0', 16],
  ['172.16.0.0', 12],
  ['192.0.0.0', 24],
  ['192.0.2.0', 24],
  ['192.88.99.0', 24],
  ['192.168.0.0', 16],
  ['198.18.0.0', 15],
  ['198.51.100.0', 24],
  ['203.0.113.0', 24],
  ['224.0.0.0', 4],
  ['240.0.0.0', 4],
] as const) {
  blocked.addSubnet(network, prefix, 'ipv4');
}
for (const [network, prefix] of [
  ['::', 128],
  ['::1', 128],
  ['64:ff9b::', 96],
  ['64:ff9b:1::', 48],
  ['100::', 64],
  ['2001::', 23],
  ['2001:db8::', 32],
  ['2002::', 16],
  ['fc00::', 7],
  ['fe80::', 10],
  ['fec0::', 10],
  ['ff00::', 8],
] as const) {
  blocked.addSubnet(network, prefix, 'ipv6');
}

/** Whether an IP address is on the public internet (not private, loopback, link-local, ...). */
export function isPublicAddress(address: string): boolean {
  const family = isIP(address);
  if (family === 0) return false;
  // BlockList already checks IPv4-mapped IPv6 (::ffff:a.b.c.d) against the IPv4 rules, and a
  // mapped-range rule would also catch every plain IPv4 address, so there is none.
  return !blocked.check(address, family === 4 ? 'ipv4' : 'ipv6');
}

type LookupCallback = (
  error: NodeJS.ErrnoException | null,
  address: string | LookupAddress[],
  family?: number,
) => void;

/** A `lookup` for `https.request` that refuses hosts resolving to non-public addresses. */
function publicOnlyLookup(
  hostname: string,
  options: { all?: boolean; family?: number | string },
  callback: LookupCallback,
): void {
  dnsLookup(hostname, { ...options, all: true } as { all: true }, (error, addresses) => {
    if (error) return callback(error, []);
    const refused = addresses.find((a) => !isPublicAddress(a.address));
    if (refused || addresses.length === 0) {
      const denied = Object.assign(new Error('Refused non-public address'), {
        code: 'EADDRNOTPUBLIC',
      });
      return callback(denied, []);
    }
    if (options.all) return callback(null, addresses);
    const [first] = addresses as [LookupAddress];
    callback(null, first.address, first.family);
  });
}

export interface HttpsResult {
  status: number;
  location: string | null;
  body: string;
}

/** One HTTPS GET, no redirects. Injected in tests. */
export type HttpsGet = (
  url: URL,
  limits: { timeoutMs: number; maxBytes: number },
) => Promise<HttpsResult>;

/** The default `HttpsGet`: node:https with a connect-time public-address check. */
export const httpsGet: HttpsGet = (url, { timeoutMs, maxBytes }) =>
  new Promise((resolve, reject) => {
    const literal = url.hostname.replace(/^\[|\]$/g, '');
    if (isIP(literal) !== 0 && !isPublicAddress(literal)) {
      reject(new FeedError('The subscribed calendar’s address is not on the public internet'));
      return;
    }
    const req = request(
      url,
      {
        method: 'GET',
        lookup: publicOnlyLookup,
        headers: {
          Accept: 'text/calendar, */*;q=0.5',
          'User-Agent': `${SERVER_NAME}/${SERVER_VERSION}`,
        },
      },
      (res: IncomingMessage) => {
        const status = res.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          res.resume();
          resolve({ status, location: res.headers.location ?? null, body: '' });
          return;
        }
        if (status !== 200) {
          res.resume();
          resolve({ status, location: null, body: '' });
          return;
        }
        const declared = Number(res.headers['content-length'] ?? Number.NaN);
        if (declared > maxBytes) {
          req.destroy(new FeedError('The subscribed calendar’s feed is too large'));
          return;
        }
        const chunks: Buffer[] = [];
        let size = 0;
        res.on('data', (chunk: Buffer) => {
          size += chunk.length;
          if (size > maxBytes) {
            req.destroy(new FeedError('The subscribed calendar’s feed is too large'));
            return;
          }
          chunks.push(chunk);
        });
        res.on('end', () => {
          resolve({ status, location: null, body: Buffer.concat(chunks).toString('utf8') });
        });
        res.on('error', (error) => {
          reject(
            error instanceof FeedError
              ? error
              : new FeedError('Could not fetch the subscribed calendar’s feed'),
          );
        });
      },
    );
    // A whole-request deadline: a socket timeout alone misses slow connects and trickled bodies.
    const deadline = setTimeout(() => {
      req.destroy(new FeedError('The subscribed calendar’s feed timed out'));
    }, timeoutMs);
    req.on('close', () => clearTimeout(deadline));
    req.on('error', (error: unknown) => {
      if (error instanceof FeedError) return reject(error);
      const code = (error as { code?: unknown } | null)?.code;
      if (code === 'EADDRNOTPUBLIC') {
        return reject(
          new FeedError('The subscribed calendar’s address is not on the public internet'),
        );
      }
      // Never pass on the raw error: some include the full URL.
      reject(
        new FeedError(
          typeof code === 'string' && /^[A-Z0-9_]{2,40}$/.test(code)
            ? `Could not fetch the subscribed calendar’s feed (${code})`
            : 'Could not fetch the subscribed calendar’s feed',
        ),
      );
    });
    req.end();
  });

export interface FeedFetcherOptions {
  get?: HttpsGet;
  timeoutMs?: number;
  maxBytes?: number;
}

/** A `FeedFetcher` that follows redirects by hand, re-checking each hop. */
export function createFeedFetcher(options: FeedFetcherOptions = {}): FeedFetcher {
  const get = options.get ?? httpsGet;
  const limits = {
    timeoutMs: options.timeoutMs ?? FEED_TIMEOUT_MS,
    maxBytes: options.maxBytes ?? FEED_MAX_BYTES,
  };
  return async (feedUrl) => {
    let target = normaliseFeedUrl(feedUrl.href);
    for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
      if (target === null) {
        throw new FeedError('The subscribed calendar’s address is not a usable https URL');
      }
      const result = await get(target, limits);
      if (result.status >= 300 && result.status < 400) {
        if (!result.location)
          throw new FeedError('The subscribed calendar’s feed redirected nowhere');
        if (!URL.canParse(result.location, target.href)) {
          throw new FeedError('The subscribed calendar’s feed redirected to an invalid address');
        }
        target = normaliseFeedUrl(new URL(result.location, target).href);
        continue;
      }
      if (result.status !== 200) {
        throw new FeedError(`The subscribed calendar’s feed returned HTTP ${result.status}`);
      }
      if (!/BEGIN:VCALENDAR/i.test(result.body.slice(0, 4096))) {
        throw new FeedError('The subscribed calendar’s feed is not iCalendar data');
      }
      return result.body;
    }
    throw new FeedError('Too many redirects from the subscribed calendar’s feed');
  };
}
