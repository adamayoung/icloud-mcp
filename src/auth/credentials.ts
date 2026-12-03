import { inspect } from 'node:util';

const REDACTED = '[REDACTED]';

/**
 * An Apple ID and app-specific password supplied by the caller for a single HTTP request.
 *
 * Instances are never persisted. The secret lives in a private field and every way of turning the
 * object into text (JSON, `util.inspect`/`console.log`, string interpolation) is redacted, so an
 * accidental log line cannot leak it. Read `appPassword` only at the point you hand it to IMAP or
 * CalDAV.
 */
export class AppleCredentials {
  readonly #appleId: string;
  readonly #appPassword: string;

  constructor(appleId: string, appPassword: string) {
    if (appleId.length === 0) throw new Error('Apple ID is required');
    if (appPassword.length === 0) throw new Error('App-specific password is required');
    this.#appleId = appleId;
    this.#appPassword = appPassword;
    Object.freeze(this);
  }

  /** The Apple ID (usually an email address). Treat as personal data: don't log it. */
  get appleId(): string {
    return this.#appleId;
  }

  /** The app-specific password. Never log, store or return this. */
  get appPassword(): string {
    return this.#appPassword;
  }

  toJSON(): Record<string, string> {
    return { appleId: REDACTED, appPassword: REDACTED };
  }

  toString(): string {
    return `AppleCredentials(${REDACTED})`;
  }

  [inspect.custom](): string {
    return this.toString();
  }
}

export type ParseResult =
  { ok: true; credentials: AppleCredentials } | { ok: false; reason: 'missing' | 'malformed' };

const BASE64 = /^[A-Za-z0-9+/]+={0,2}$/;

/**
 * Parse an RFC 7617 `Authorization: Basic base64(appleId:appPassword)` header.
 *
 * The user-id part is split at the first colon (Apple IDs can't contain one), so the password may
 * contain colons.
 */
export function parseBasicAuthorization(header: string | undefined): ParseResult {
  if (header === undefined || header.trim() === '') return { ok: false, reason: 'missing' };

  const match = /^Basic[ \t]+(\S+)[ \t]*$/i.exec(header.trim());
  const token = match?.[1];
  if (token === undefined || token.length % 4 !== 0 || !BASE64.test(token)) {
    return { ok: false, reason: 'malformed' };
  }

  const decoded = Buffer.from(token, 'base64').toString('utf8');
  const separator = decoded.indexOf(':');
  if (separator <= 0) return { ok: false, reason: 'malformed' };

  const appleId = decoded.slice(0, separator).trim();
  const appPassword = decoded.slice(separator + 1);
  if (appleId.length === 0 || appPassword.length === 0) {
    return { ok: false, reason: 'malformed' };
  }
  return { ok: true, credentials: new AppleCredentials(appleId, appPassword) };
}
