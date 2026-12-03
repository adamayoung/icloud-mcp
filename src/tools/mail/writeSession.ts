import type { ImapFlow } from 'imapflow';
import type { AppleCredentials } from '../../auth/credentials.js';
import { openICloudImap, type ImapSession } from './session.js';

/**
 * The IMAP session write tools get: the read-only `ImapSession` plus exactly the write commands
 * they need. Nothing that empties a mailbox, deletes or renames folders, or replaces flags
 * wholesale is reachable. `messageDelete` is here only for `moveMessage`'s COPY
 * fallback in `writes.ts`, which is the one place allowed to call it.
 */
export type ImapWriteSession = ImapSession &
  Pick<
    ImapFlow,
    | 'messageFlagsAdd'
    | 'messageFlagsRemove'
    | 'messageMove'
    | 'messageCopy'
    | 'messageDelete'
    | 'append'
  >;

/**
 * Open `path` with SELECT (read-write), run `work`, release the lock. Only write tools' commit
 * step may use this; everything else opens mailboxes with `withReadOnlyMailbox`.
 */
export async function withWritableMailbox<T>(
  session: ImapWriteSession,
  path: string,
  work: () => Promise<T>,
): Promise<T> {
  const lock = await session.getMailboxLock(path, { readOnly: false });
  try {
    return await work();
  } finally {
    lock.release();
  }
}

/** Opens an IMAP session that can write, for one write tool call. */
export type ImapWriteConnector = (credentials: AppleCredentials) => Promise<ImapWriteSession>;

export const connectToICloudForWrites: ImapWriteConnector = (credentials) =>
  openICloudImap(credentials);
