import { createHash } from 'node:crypto';

/**
 * Reads are tools annotated `readOnlyHint: true`; every other tool call counts as a write.
 * `login` is an attempt on the OAuth sign-in page.
 */
export type CallKind = 'read' | 'write' | 'login';

export interface CallWindow {
  /** Calls allowed inside one window. */
  limit: number;
  /** Window length in milliseconds. */
  windowMs: number;
}

export interface ToolCallLimiterOptions {
  read: readonly CallWindow[];
  write: readonly CallWindow[];
  /** Sign-in page attempts. Unlimited when left out. */
  login?: readonly CallWindow[];
  /** Clock, injectable for tests. */
  now?: () => number;
  /** Counters kept before stale ones are swept. */
  maxEntries?: number;
}

/** Why a call was refused: which limit it hit and when it may try again. */
export interface CallRefusal {
  kind: CallKind;
  limit: number;
  windowMs: number;
  retryAfterMs: number;
}

interface Counter {
  count: number;
  resetAt: number;
}

/**
 * Per-account tool call limits: a safety net against an agent stuck in a loop, not a quota. Also
 * caps sign-in attempts per account, whichever IPs they come from.
 *
 * Fixed windows per account, kind and window length (e.g. 30 writes a minute and 300 an hour).
 * A refused call isn't counted. Accounts are keyed by a hash of the lower-cased Apple ID, so the
 * Apple ID itself is never held in memory between requests. In memory only: a restart resets it.
 */
export class ToolCallLimiter {
  readonly #windows: Record<CallKind, readonly CallWindow[]>;
  readonly #now: () => number;
  readonly #maxEntries: number;
  readonly #counters = new Map<string, Counter>();

  constructor(options: ToolCallLimiterOptions) {
    this.#windows = { read: options.read, write: options.write, login: options.login ?? [] };
    this.#now = options.now ?? Date.now;
    this.#maxEntries = options.maxEntries ?? 10_000;
  }

  /** Count one call, or refuse it (counting nothing) when any of its windows is full. */
  take(appleId: string, kind: CallKind): CallRefusal | undefined {
    const account = accountKey(appleId);
    const now = this.#now();
    const counters = this.#windows[kind].map((window) => ({
      window,
      key: `${account}:${kind}:${window.windowMs}`,
    }));

    let refusal: CallRefusal | undefined;
    for (const { window, key } of counters) {
      const counter = this.#current(key, now);
      if (counter !== undefined && counter.count >= window.limit) {
        const retryAfterMs = counter.resetAt - now;
        if (refusal === undefined || retryAfterMs > refusal.retryAfterMs) {
          refusal = { kind, limit: window.limit, windowMs: window.windowMs, retryAfterMs };
        }
      }
    }
    if (refusal !== undefined) return refusal;

    for (const { window, key } of counters) {
      const counter = this.#current(key, now);
      if (counter !== undefined) {
        counter.count += 1;
        continue;
      }
      if (this.#counters.size >= this.#maxEntries) this.#sweep(now);
      this.#counters.set(key, { count: 1, resetAt: now + window.windowMs });
    }
    return undefined;
  }

  #current(key: string, now: number): Counter | undefined {
    const counter = this.#counters.get(key);
    if (counter === undefined) return undefined;
    if (counter.resetAt <= now) {
      this.#counters.delete(key);
      return undefined;
    }
    return counter;
  }

  #sweep(now: number): void {
    for (const [key, counter] of this.#counters) {
      if (counter.resetAt <= now) this.#counters.delete(key);
    }
    while (this.#counters.size >= this.#maxEntries) {
      const oldest = this.#counters.keys().next();
      if (oldest.done === true) break;
      this.#counters.delete(oldest.value);
    }
  }
}

function accountKey(appleId: string): string {
  return createHash('sha256').update(appleId.trim().toLowerCase()).digest('base64url').slice(0, 22);
}

/** The tool error text for a refused call. Says nothing was done, and when to try again. */
export function callRefusalMessage(tool: string, refusal: CallRefusal): string {
  const per = describeWindow(refusal.windowMs);
  const wait = Math.max(1, Math.ceil(refusal.retryAfterMs / 1000));
  const what = refusal.kind === 'write' ? 'write tool calls' : 'read tool calls';
  return (
    `Rate limit reached: this account is allowed ${refusal.limit} ${what} ${per}, so ${tool} ` +
    `was not run and nothing was changed. Try again in ${wait} seconds. If you are repeating ` +
    'the same call in a loop, stop and check with the user instead.'
  );
}

function describeWindow(ms: number): string {
  if (ms === 60_000) return 'per minute';
  if (ms === 3_600_000) return 'per hour';
  if (ms === 86_400_000) return 'per day';
  return `per ${Math.round(ms / 1000)} seconds`;
}
