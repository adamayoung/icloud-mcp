import type { AppleCredentials } from '../../auth/credentials.js';
import { CalDavError, type CalDavClient } from '../calendar/caldav.js';
import { holdsEvents } from '../calendar/index.js';
import { CardDavError, type CardDavClient } from '../contacts/carddav.js';
import { listFolders, mailboxState } from '../mail/operations.js';
import {
  ICLOUD_IMAP_HOST,
  ICLOUD_IMAP_PORT,
  type ImapConnector,
  type ImapSession,
} from '../mail/session.js';

/**
 * Connection checks. Each step reports ok/failed and how long it took. Failures are described
 * with our own words plus a status or error code, never the upstream error text, so nothing the
 * server or socket says (which can echo the Apple ID) reaches the result. Hosts are reported, but
 * not full URLs: iCloud paths contain the account's numeric id.
 */

export interface Step {
  step: string;
  ok: boolean;
  ms: number;
  detail?: string;
  error?: string;
}

const AUTH_REJECTED = 'iCloud rejected the Apple ID or app-specific password';

async function timed<T>(
  steps: Step[],
  step: string,
  work: () => Promise<T>,
  describe: (value: T) => string | undefined = () => undefined,
  describeError: (error: unknown) => string,
): Promise<T | undefined> {
  const started = performance.now();
  try {
    const value = await work();
    const detail = describe(value);
    steps.push({ step, ok: true, ms: elapsed(started), ...(detail ? { detail } : {}) });
    return value;
  } catch (error) {
    steps.push({ step, ok: false, ms: elapsed(started), error: describeError(error) });
    return undefined;
  }
}

const elapsed = (started: number) => Math.round(performance.now() - started);

/** A socket/DNS error code such as ENOTFOUND or ETIMEDOUT, if the error carries one. */
function errorCode(error: unknown): string | undefined {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === 'string' && /^[A-Z0-9_]{2,40}$/.test(code) ? code : undefined;
}

function describeImapError(error: unknown): string {
  if ((error as { authenticationFailed?: unknown } | null)?.authenticationFailed === true) {
    return AUTH_REJECTED;
  }
  const code = errorCode(error);
  return code ? `IMAP request failed (${code})` : 'IMAP request failed';
}

export interface MailDiagnosis {
  ok: boolean;
  host: string;
  port: number;
  tls: true;
  authenticated: boolean;
  steps: Step[];
  /** Capabilities the server announced after login, e.g. IMAP4rev1, IDLE, CONDSTORE. */
  capabilities: string[];
  server: { name: string | null; vendor: string | null; version: string | null } | null;
}

/** Connect, log in, LIST and STATUS INBOX. Never selects a mailbox or changes anything. */
export async function diagnoseMail(
  connect: ImapConnector,
  credentials: AppleCredentials,
): Promise<MailDiagnosis> {
  const steps: Step[] = [];
  const result: MailDiagnosis = {
    ok: false,
    host: ICLOUD_IMAP_HOST,
    port: ICLOUD_IMAP_PORT,
    tls: true,
    authenticated: false,
    steps,
    capabilities: [],
    server: null,
  };

  const session: ImapSession | undefined = await timed(
    steps,
    'connect and log in',
    () => connect(credentials),
    undefined,
    describeImapError,
  );
  if (session === undefined) return result;
  result.authenticated = true;

  try {
    result.capabilities = [...session.capabilities.keys()].sort();
    const info = session.serverInfo;
    if (info) {
      result.server = {
        name: info.name || null,
        vendor: info.vendor || null,
        version: info.version || null,
      };
    }
    const folders = await timed(
      steps,
      'list folders',
      () => listFolders(session),
      (f) => `${f.length} folders`,
      describeImapError,
    );
    const inbox = await timed(
      steps,
      'status INBOX',
      () => mailboxState(session, 'INBOX'),
      (s) => `${s.messages ?? '?'} messages`,
      describeImapError,
    );
    result.ok = folders !== undefined && inbox !== undefined;
    return result;
  } finally {
    try {
      await session.logout();
    } catch {
      session.close();
    }
  }
}

function describeDavError(error: unknown): string {
  if (error instanceof CalDavError || error instanceof CardDavError) {
    if (error.isAuthFailure) return AUTH_REJECTED;
    return error.status === undefined ? 'Request failed' : `HTTP ${error.status}`;
  }
  return 'Request failed';
}

export interface DavServiceDiagnosis {
  service: 'caldav' | 'carddav';
  ok: boolean;
  /** Where discovery started. */
  host: string;
  /** The account's shard host the home lives on, e.g. p42-caldav.icloud.com. */
  homeHost: string | null;
  steps: Step[];
}

/** CalDAV discovery (principal, calendar home) and a calendar listing. PROPFIND only. */
export async function diagnoseCalDav(
  client: CalDavClient,
  baseUrl: string,
): Promise<DavServiceDiagnosis> {
  const steps: Step[] = [];
  const principal = await timed(
    steps,
    'find principal',
    () => client.principalUrl(),
    undefined,
    describeDavError,
  );
  const home =
    principal === undefined
      ? undefined
      : await timed(
          steps,
          'find calendar home',
          () => client.calendarHome(),
          undefined,
          describeDavError,
        );
  const calendars =
    home === undefined
      ? undefined
      : await timed(
          steps,
          'list calendars',
          async () => (await client.listCalendars()).filter(holdsEvents),
          (c) => {
            const subscribed = c.filter((cal) => cal.subscription !== null);
            if (subscribed.length === 0) return `${c.length} calendars`;
            const withFeed = subscribed.filter((cal) => cal.subscription?.feed).length;
            return `${c.length} calendars (${subscribed.length} subscribed, ${withFeed} with a feed address)`;
          },
          describeDavError,
        );
  return {
    service: 'caldav',
    ok: calendars !== undefined,
    host: new URL(baseUrl).host,
    homeHost: home === undefined ? null : new URL(home).host,
    steps,
  };
}

/**
 * CardDAV discovery (principal, address book home), the address books and how many vCards they
 * hold. PROPFIND only.
 */
export async function diagnoseCardDav(
  client: CardDavClient,
  baseUrl: string,
): Promise<DavServiceDiagnosis> {
  const steps: Step[] = [];
  const home = await timed(
    steps,
    'find principal and address book home',
    () => client.addressBookHome(),
    undefined,
    describeDavError,
  );
  const books =
    home === undefined
      ? undefined
      : await timed(
          steps,
          'list address books',
          () => client.listAddressBooks(),
          (b) => `${b.length} address books`,
          describeDavError,
        );
  const cards =
    books === undefined
      ? undefined
      : await timed(
          steps,
          'count contacts',
          async () => {
            let total = 0;
            for (const book of books) total += (await client.listCardHrefs(book.url)).length;
            return total;
          },
          (n) => `${n} vCards`,
          describeDavError,
        );
  return {
    service: 'carddav',
    ok: cards !== undefined,
    host: new URL(baseUrl).host,
    homeHost: home === undefined ? null : new URL(home).host,
    steps,
  };
}

/** True when any step failed because iCloud rejected the credentials. */
export const rejectedCredentials = (steps: Step[]) => steps.some((s) => s.error === AUTH_REJECTED);
