import { z } from 'zod';

/**
 * The marker `account_list_changes` hands back. The server keeps no state, so everything needed
 * to answer "what changed since then" travels in the cursor: per mail folder the UIDVALIDITY and
 * UIDNEXT seen last time, per calendar the RFC 6578 sync token, and when the cursor was issued.
 *
 * It's base64url JSON, not encrypted or signed. That's fine: it holds no credentials, and a
 * tampered cursor can only make the caller's own query start from somewhere else. Everything in
 * it is still validated, and folder paths and calendar ids are only ever used to look up entries
 * for folders and calendars the caller is asking about now.
 */

export const MAX_CURSOR_LENGTH = 32_768;
const PREFIX = 'c1.';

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
  return PREFIX + Buffer.from(JSON.stringify(cursor), 'utf8').toString('base64url');
}

export function decodeCursor(value: string): ChangeCursor {
  if (!value.startsWith(PREFIX) || value.length > MAX_CURSOR_LENGTH) {
    throw new InvalidCursorError();
  }
  const payload = value.slice(PREFIX.length);
  if (!/^[A-Za-z0-9_-]*$/.test(payload)) throw new InvalidCursorError();
  let json: unknown;
  try {
    json = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
  } catch {
    throw new InvalidCursorError();
  }
  const parsed = cursorSchema.safeParse(json);
  if (!parsed.success) throw new InvalidCursorError();
  return parsed.data;
}
