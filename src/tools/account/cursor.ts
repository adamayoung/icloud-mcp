import { deflateRawSync, inflateRawSync } from 'node:zlib';
import { z } from 'zod';

/**
 * The marker `account_list_changes` hands back. The server keeps no state, so everything needed
 * to answer "what changed since then" travels in the cursor: per mail folder the UIDVALIDITY and
 * UIDNEXT seen last time, per calendar the RFC 6578 sync token, and when the cursor was issued.
 *
 * It's deflated JSON in base64url (`c2.`; the older uncompressed `c1.` form is still read), not
 * encrypted or signed. Sync tokens and folder names repeat a lot, so deflate roughly halves it or
 * better. That's fine: it holds no credentials, and a
 * tampered cursor can only make the caller's own query start from somewhere else. Everything in
 * it is still validated, and folder paths and calendar ids are only ever used to look up entries
 * for folders and calendars the caller is asking about now.
 */

export const MAX_CURSOR_LENGTH = 32_768;
/** Inflated JSON can't be bigger than this, so a crafted cursor can't balloon in memory. */
const MAX_JSON_LENGTH = 256 * 1024;
const PLAIN_PREFIX = 'c1.';
const PREFIX = 'c2.';

const cursorSchema = z.object({
  /** Issued at, epoch ms. */
  t: z.number().int().nonnegative(),
  mail: z
    .record(
      z.string().min(1).max(512),
      z.object({
        v: z.string().regex(/^\d{1,20}$/),
        n: z.number().int().positive(),
      }),
    )
    .optional(),
  cal: z.record(z.string().min(1).max(255), z.string().min(1).max(2048)).optional(),
});

export type ChangeCursor = z.infer<typeof cursorSchema>;

export class InvalidCursorError extends Error {
  override readonly name = 'InvalidCursorError';
  constructor() {
    super(
      'That cursor is not one this server issued (or it was cut short). Call account_list_changes ' +
        'without a cursor to start again.',
    );
  }
}

export function encodeCursor(cursor: ChangeCursor): string {
  const json = Buffer.from(JSON.stringify(cursor), 'utf8');
  return PREFIX + deflateRawSync(json, { level: 9 }).toString('base64url');
}

export function decodeCursor(value: string): ChangeCursor {
  if (value.length > MAX_CURSOR_LENGTH) throw new InvalidCursorError();
  const compressed = value.startsWith(PREFIX);
  if (!compressed && !value.startsWith(PLAIN_PREFIX)) throw new InvalidCursorError();
  const payload = value.slice(PREFIX.length);
  if (!/^[A-Za-z0-9_-]*$/.test(payload)) throw new InvalidCursorError();
  let json: unknown;
  try {
    const bytes = Buffer.from(payload, 'base64url');
    const raw = compressed ? inflateRawSync(bytes, { maxOutputLength: MAX_JSON_LENGTH }) : bytes;
    json = JSON.parse(raw.toString('utf8'));
  } catch {
    throw new InvalidCursorError();
  }
  const parsed = cursorSchema.safeParse(json);
  if (!parsed.success) throw new InvalidCursorError();
  return parsed.data;
}
