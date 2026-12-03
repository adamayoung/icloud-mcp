import { createHash, hkdfSync, randomBytes } from 'node:crypto';
import { UsedTokens } from '../oauth/replay.js';
import { fingerprint, randomId, TokenSealer } from '../oauth/sealer.js';

/** How long a preview's confirm token stays valid. */
export const CONFIRM_TTL_MS = 10 * 60 * 1000;

/** Why a confirm token was refused. Each maps to a message telling the model to preview again. */
export type ConfirmRefusal = 'invalid' | 'expired' | 'used';

/** What a checked confirm token was issued for. */
export interface ConfirmClaim {
  /** Hash of the tool, its arguments and the preview the token was issued with. */
  readonly binding: string;
  /** Single-use id. */
  readonly jti: string;
  readonly expiresAtMs: number;
}

/**
 * Confirm tokens for the current request's Apple ID. A write tool called without a token returns a
 * preview plus a token from `issue`; called again with it, `check` proves the caller saw that
 * exact preview for this exact action, and `consume` makes the token single-use.
 */
export interface WriteConfirmations {
  issue(tool: string, binding: string): { confirmToken: string; expiresAt: string };
  check(tool: string, token: string): ConfirmClaim | ConfirmRefusal;
  /** False if the token was already used (or is being used by a concurrent call). */
  consume(claim: ConfirmClaim): boolean;
}

interface Payload {
  v: 1;
  /** Tool name. */
  t: string;
  /** Account fingerprint: a token can't be used by another Apple ID. */
  a: string;
  /** Binding hash (tool + arguments + preview). */
  h: string;
  exp: number;
  jti: string;
}

/**
 * Issues and checks confirm tokens for write tools, without storing anything but the ids of
 * tokens already used.
 *
 * A token is an AES-256-GCM envelope (the same `TokenSealer` OAuth uses) under a key derived from
 * `OAUTH_TOKEN_KEY` with HKDF, so it can't be confused with an OAuth token even though the root
 * key is shared. Without OAuth (Basic auth only, local dev) the key is random per process: tokens
 * then die with a restart, which only means previewing again.
 *
 * The token holds a hash of the arguments and preview, never the arguments themselves, so it stays
 * small and holds no mail content or Apple ID.
 */
export class WriteConfirmer {
  readonly #sealer: TokenSealer;
  readonly #used: UsedTokens;
  readonly #now: () => number;
  readonly #ttlMs: number;

  constructor(options: { rootKey?: Buffer; now?: () => number; ttlMs?: number } = {}) {
    const key =
      options.rootKey === undefined
        ? randomBytes(32)
        : Buffer.from(hkdfSync('sha256', options.rootKey, '', 'icloud-mcp/write-confirm/v1', 32));
    this.#sealer = new TokenSealer(key);
    this.#now = options.now ?? Date.now;
    this.#used = new UsedTokens({ now: this.#now });
    this.#ttlMs = options.ttlMs ?? CONFIRM_TTL_MS;
  }

  /** Bind confirm tokens to one request's Apple ID. */
  forAccount(appleId: string): WriteConfirmations {
    const account = fingerprint(`account:${appleId.trim().toLowerCase()}`);
    return {
      issue: (tool, binding) => {
        const exp = this.#now() + this.#ttlMs;
        const payload: Payload = { v: 1, t: tool, a: account, h: binding, exp, jti: randomId() };
        return {
          confirmToken: this.#sealer.seal('confirm', payload),
          expiresAt: new Date(exp).toISOString(),
        };
      },
      check: (tool, token) => {
        const payload = asPayload(this.#sealer.open('confirm', token));
        if (payload === undefined || payload.t !== tool || payload.a !== account) return 'invalid';
        if (payload.exp <= this.#now()) return 'expired';
        return { binding: payload.h, jti: payload.jti, expiresAtMs: payload.exp };
      },
      consume: (claim) => this.#used.consume(claim.jti, claim.expiresAtMs),
    };
  }

  toJSON(): string {
    return '[WriteConfirmer]';
  }
}

function asPayload(value: unknown): Payload | undefined {
  if (typeof value !== 'object' || value === null) return undefined;
  const p = value as Partial<Payload>;
  if (
    p.v !== 1 ||
    typeof p.t !== 'string' ||
    typeof p.a !== 'string' ||
    typeof p.h !== 'string' ||
    typeof p.exp !== 'number' ||
    typeof p.jti !== 'string'
  ) {
    return undefined;
  }
  return p as Payload;
}

/**
 * A stable hash of JSON-like data: object keys sorted, `undefined` dropped. Used to bind a confirm
 * token to the exact arguments and preview, whatever order the client sent the keys in.
 */
export function bindingHash(value: unknown): string {
  return createHash('sha256').update(canonicalJson(value)).digest('base64url');
}

export function canonicalJson(value: unknown): string {
  if (typeof value === 'bigint') return JSON.stringify(value.toString());
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value) ?? 'null';
  }
  if (value instanceof Date) return JSON.stringify(value.toISOString());
  if (Array.isArray(value)) return `[${value.map((item) => canonicalJson(item)).join(',')}]`;
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalJson(v)}`).join(',')}}`;
}
