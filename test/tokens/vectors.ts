/** The shapes of the files in `test/fixtures/tokens`. */

export interface SealedVectors {
  /** 32 bytes in base64, the way OAUTH_TOKEN_KEY is given. Made up, and used nowhere else. */
  key: string;
  opens: { name: string; kind: string; token: string; payload: object }[];
  refused: { name: string; kind: string; token: string }[];
}

export interface ConfirmVectors {
  key: string;
  appleId: string;
  /** Clock the tokens were issued at, epoch ms. */
  issuedAt: number;
  /** What `check` says for a token, account, tool and time. */
  checks: {
    name: string;
    appleId: string;
    tool: string;
    at: number;
    token: string;
    result: { binding: string; jti: string; expiresAtMs: number } | string;
  }[];
}

export interface HashVectors {
  fingerprint: { value: string; hash: string }[];
  /** `value` is what was hashed; `canonical` the text its hash is taken of. */
  binding: { value: unknown; canonical: string; hash: string }[];
}

export interface CursorVectors {
  decodes: { name: string; cursor: string; value: object }[];
  refused: { name: string; cursor: string }[];
}
