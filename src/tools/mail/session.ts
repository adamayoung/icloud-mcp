import { ImapFlow } from 'imapflow';
import type { AppleCredentials } from '../../auth/credentials.js';

export const ICLOUD_IMAP_HOST = 'imap.mail.me.com';
export const ICLOUD_IMAP_PORT = 993;

/**
 * The slice of `ImapFlow` the mail tools use. Only read operations are listed on purpose: nothing
 * that writes (STORE, APPEND, COPY, MOVE, EXPUNGE, CREATE, DELETE...) can be reached through it.
 * `status` is IMAP STATUS, which reads counters without selecting the mailbox. `capabilities`
 * and `serverInfo` are what the server announced at login. Tests provide a fake that implements
 * just this.
 */
export type ImapSession = Pick<
  ImapFlow,
  | 'list'
  | 'status'
  | 'getMailboxLock'
  | 'search'
  | 'fetchAll'
  | 'fetchOne'
  | 'download'
  | 'logout'
  | 'close'
  | 'capabilities'
  | 'serverInfo'
>;

/** Opens an authenticated IMAP session for one tool call. */
export type ImapConnector = (credentials: AppleCredentials) => Promise<ImapSession>;

/** Connects to iCloud Mail over implicit TLS with the caller's app-specific password. */
export const connectToICloud: ImapConnector = (credentials) => openICloudImap(credentials);

/** The full imapflow client. Only the connectors hand it out, narrowed to a session type. */
export async function openICloudImap(credentials: AppleCredentials): Promise<ImapFlow> {
  const client = new ImapFlow({
    host: ICLOUD_IMAP_HOST,
    port: ICLOUD_IMAP_PORT,
    secure: true,
    auth: { user: credentials.appleId, pass: credentials.appPassword },
    // imapflow's own logger would print the Apple ID and mailbox contents; keep it off.
    logger: false,
    // One short-lived connection per tool call: no IDLE, fail fast.
    disableAutoIdle: true,
    connectionTimeout: 15_000,
    greetingTimeout: 10_000,
    socketTimeout: 60_000,
  });
  await client.connect();
  return client;
}

/** Run `work` on a fresh session and always tear the connection down afterwards. */
export async function withImapSession<S extends ImapSession, T>(
  connect: (credentials: AppleCredentials) => Promise<S>,
  credentials: AppleCredentials,
  work: (session: S) => Promise<T>,
): Promise<T> {
  const session = await connect(credentials);
  try {
    return await work(session);
  } finally {
    try {
      await session.logout();
    } catch {
      session.close();
    }
  }
}

/**
 * Open `path` with EXAMINE (read-only), run `work`, release the lock. Under EXAMINE the server
 * cannot set `\Seen` or change anything else in the mailbox, and imapflow fetches bodies with
 * `BODY.PEEK` on top of that.
 */
export async function withReadOnlyMailbox<T>(
  session: ImapSession,
  path: string,
  work: () => Promise<T>,
): Promise<T> {
  const lock = await session.getMailboxLock(path, { readOnly: true });
  try {
    return await work();
  } finally {
    lock.release();
  }
}
