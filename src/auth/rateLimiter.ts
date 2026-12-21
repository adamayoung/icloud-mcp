import { createHmac, randomBytes } from 'node:crypto';
import type { AppleCredentials } from './credentials.js';

export interface FailedAuthLimiterOptions {
  /** Failures allowed per key inside one window before the key is blocked. */
  limit: number;
  /** Window length in milliseconds. The block lifts when the window ends. */
  windowMs: number;
  /** Clock, injectable for tests. */
  now?: () => number;
  /** Keys tracked before stale entries are swept. */
  maxEntries?: number;
}

interface Entry {
  failures: number;
  resetAt: number;
}

/** Whether credentials may be tried now. When they may, call `release` once iCloud has answered. */
export type AttemptResult =
  { allowed: true; release: () => void } | { allowed: false; retryAfterMs: number };

/** Suggested wait when only unanswered attempts, not failures, are in the way. */
const PENDING_RETRY_MS = 1_000;

/**
 * In-memory, fixed-window counter of failed authentication attempts per client key (IP).
 *
 * Successful requests don't count. Because the server can only learn that an app-specific
 * password is wrong when iCloud rejects it, tool handlers report those failures through
 * `ToolContext.reportAuthFailure()`, which lands here too.
 *
 * iCloud takes a moment to answer, so credentials still being checked count as possible failures:
 * see `begin`.
 */
export class FailedAuthLimiter {
  readonly #limit: number;
  readonly #windowMs: number;
  readonly #now: () => number;
  readonly #maxEntries: number;
  readonly #entries = new Map<string, Entry>();
  /** Per client key: credentials being checked now (as keyed hashes) and how many uses each has. */
  readonly #pending = new Map<string, Map<string, number>>();
  readonly #hashKey = randomBytes(32);

  constructor(options: FailedAuthLimiterOptions) {
    this.#limit = options.limit;
    this.#windowMs = options.windowMs;
    this.#now = options.now ?? Date.now;
    this.#maxEntries = options.maxEntries ?? 10_000;
  }

  /** Milliseconds until `key` may try again, or 0 if it isn't blocked. */
  retryAfterMs(key: string): number {
    const entry = this.#current(key);
    if (entry === undefined || entry.failures < this.#limit) return 0;
    return entry.resetAt - this.#now();
  }

  /**
   * Start trying `credentials` for `key`, unless its failures plus the other credentials still
   * being checked already fill the limit. Parallel requests with the same credentials share one
   * place, so a client making many calls at once isn't held back.
   */
  begin(key: string, credentials: AppleCredentials): AttemptResult {
    const retryAfterMs = this.retryAfterMs(key);
    if (retryAfterMs > 0) return { allowed: false, retryAfterMs };

    const pending = this.#pending.get(key);
    if (pending !== undefined && !pending.has(this.#hash(credentials))) {
      const failures = this.#current(key)?.failures ?? 0;
      if (failures + pending.size >= this.#limit) {
        return { allowed: false, retryAfterMs: PENDING_RETRY_MS };
      }
    }
    return { allowed: true, release: this.hold(key, credentials) };
  }

  /**
   * Keep already admitted credentials counted as being checked until the returned function is
   * called. For work that can outlive the request `begin` admitted, such as a tool call whose
   * client hung up.
   */
  hold(key: string, credentials: AppleCredentials): () => void {
    const hash = this.#hash(credentials);
    const pending = this.#pending.get(key) ?? new Map<string, number>();
    this.#pending.set(key, pending);
    pending.set(hash, (pending.get(hash) ?? 0) + 1);

    let released = false;
    return () => {
      if (released) return;
      released = true;
      const uses = (pending.get(hash) ?? 1) - 1;
      if (uses > 0) {
        pending.set(hash, uses);
        return;
      }
      pending.delete(hash);
      if (pending.size === 0) this.#pending.delete(key);
    };
  }

  recordFailure(key: string): void {
    const entry = this.#current(key);
    if (entry !== undefined) {
      entry.failures += 1;
      return;
    }
    if (this.#entries.size >= this.#maxEntries) this.#sweep();
    this.#entries.set(key, { failures: 1, resetAt: this.#now() + this.#windowMs });
  }

  /** Keyed with a per-process secret, so what's held says nothing about the credentials. */
  #hash(credentials: AppleCredentials): string {
    return createHmac('sha256', this.#hashKey)
      .update(`${credentials.appleId}\0${credentials.appPassword}`)
      .digest('base64url');
  }

  #current(key: string): Entry | undefined {
    const entry = this.#entries.get(key);
    if (entry === undefined) return undefined;
    if (entry.resetAt <= this.#now()) {
      this.#entries.delete(key);
      return undefined;
    }
    return entry;
  }

  #sweep(): void {
    const now = this.#now();
    for (const [key, entry] of this.#entries) {
      if (entry.resetAt <= now) this.#entries.delete(key);
    }
    // Still full (an attack from many IPs): drop the oldest entries rather than grow unbounded.
    while (this.#entries.size >= this.#maxEntries) {
      const oldest = this.#entries.keys().next();
      if (oldest.done === true) break;
      this.#entries.delete(oldest.value);
    }
  }
}
