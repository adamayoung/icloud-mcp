import type { FetchMessageObject } from 'imapflow';
import { buildDraft, type DraftSpec } from './compose.js';
import {
  mailboxState,
  NotFoundError,
  readMessage,
  SUMMARY_FETCH,
  toSummary,
  type Address,
} from './operations.js';
import { withReadOnlyMailbox, type ImapSession } from './session.js';
import { withWritableMailbox, type ImapWriteSession } from './writeSession.js';

/**
 * Mail writes. The rules (CLAUDE.md rule 1): mail is never sent, and never permanently deleted.
 * "Delete" is a move to Trash; the only EXPUNGE anywhere is `moveMessage`'s fallback for servers
 * without MOVE (iCloud), which removes the original only after iCloud confirmed the copy.
 */

/** A write that can't be done as asked (already in Trash, not a draft...). Shown to the model. */
export class WriteRefusedError extends Error {
  override readonly name = 'WriteRefusedError';
}

/**
 * A write was sent but iCloud never answered (a timeout or dropped connection), so it may have
 * been applied: it must not read as "nothing happened, try again".
 */
export class UnconfirmedWriteError extends Error {
  override readonly name = 'UnconfirmedWriteError';
}

/** Whether a failed APPEND certainly saved nothing: iCloud refused it, or it was never sent. */
function wasRefused(error: unknown): boolean {
  const { responseStatus, serverResponseCode } = (
    typeof error === 'object' && error !== null ? error : {}
  ) as { responseStatus?: string; serverResponseCode?: string };
  return (
    responseStatus === 'NO' || responseStatus === 'BAD' || serverResponseCode === 'APPENDLIMIT'
  );
}

/** The only flags write tools may set or clear. Never `\Deleted`. */
export type SettableFlag = '\\Seen' | '\\Flagged';
const SETTABLE: readonly string[] = ['\\Seen', '\\Flagged'];

/** What a preview shows about the message a write acts on. */
export interface MessageRef {
  folder: string;
  uid: number;
  /** Binds the preview to this exact message: UIDs are only unique within one UIDVALIDITY. */
  uidValidity: string;
  subject: string | null;
  from: Address[];
  date: string | null;
  seen: boolean;
  flagged: boolean;
  draft: boolean;
}

export async function messageRef(
  session: ImapSession,
  folder: string,
  uid: number,
): Promise<MessageRef> {
  const { uidValidity } = await mailboxState(session, folder);
  const message: FetchMessageObject | false = await withReadOnlyMailbox(session, folder, () =>
    session.fetchOne(String(uid), SUMMARY_FETCH, { uid: true }),
  );
  if (message === false) throw new NotFoundError(`No message with UID ${uid} in "${folder}"`);
  const summary = toSummary(message);
  return {
    folder,
    uid,
    uidValidity,
    subject: summary.subject,
    from: summary.from,
    date: summary.date,
    seen: summary.seen,
    flagged: summary.flagged,
    draft: message.flags?.has('\\Draft') ?? false,
  };
}

export type SpecialFolder = '\\Trash' | '\\Archive' | '\\Drafts';

/** iCloud's names, for when LIST doesn't mark special use. */
const FALLBACK_NAMES: Record<SpecialFolder, string[]> = {
  '\\Trash': ['Deleted Messages', 'Trash'],
  '\\Archive': ['Archive'],
  '\\Drafts': ['Drafts'],
};

export async function findSpecialFolder(session: ImapSession, use: SpecialFolder): Promise<string> {
  const folders = await session.list();
  const marked = folders.find((f) => f.specialUse === use);
  if (marked !== undefined) return marked.path;
  for (const name of FALLBACK_NAMES[use]) {
    const named = folders.find((f) => f.path === name);
    if (named !== undefined) return named.path;
  }
  throw new WriteRefusedError(
    `This account has no ${use.slice(1)} folder. Use mail_list_folders to pick one with ` +
      'mail_move_message instead.',
  );
}

/** Add or remove `\Seen` or `\Flagged` on one message. */
export async function setFlag(
  session: ImapWriteSession,
  ref: MessageRef,
  flag: SettableFlag,
  on: boolean,
): Promise<void> {
  // Belt and braces: the type already says so, but a cast must not get `\Deleted` through.
  if (!SETTABLE.includes(flag)) throw new Error(`Refusing to change flag ${String(flag)}`);
  await withWritableMailbox(session, ref.folder, async () => {
    const ok = on
      ? await session.messageFlagsAdd(String(ref.uid), [flag], { uid: true })
      : await session.messageFlagsRemove(String(ref.uid), [flag], { uid: true });
    if (!ok) {
      throw new WriteRefusedError(
        'iCloud did not apply the change. Check the message with mail_read_message before ' +
          'trying again.',
      );
    }
  });
}

export interface MoveResult {
  folder: string;
  /** The message's UID in `folder`, when iCloud reports it (UIDPLUS). */
  uid: number | null;
}

/**
 * Move one message. With MOVE it's `UID MOVE`. iCloud has no MOVE, so otherwise it's UID COPY,
 * and only once iCloud has confirmed the copy (COPYUID names the new UID) is the original
 * removed, with `UID EXPUNGE` of that one UID (UIDPLUS), never a plain EXPUNGE that would also
 * purge other messages marked `\Deleted`. Without MOVE or UIDPLUS it refuses.
 */
export async function moveMessage(
  session: ImapWriteSession,
  ref: MessageRef,
  destination: string,
): Promise<MoveResult> {
  if (destination === ref.folder) {
    throw new WriteRefusedError(`The message is already in "${destination}".`);
  }
  const caps = session.capabilities;
  const uid = String(ref.uid);
  return withWritableMailbox(session, ref.folder, async () => {
    if (caps.has('MOVE')) {
      const moved = await session.messageMove(uid, destination, { uid: true });
      if (moved === false) {
        throw new WriteRefusedError('iCloud did not move the message, so it was left in place.');
      }
      return { folder: destination, uid: moved.uidMap?.get(ref.uid) ?? null };
    }
    if (!caps.has('UIDPLUS')) {
      throw new WriteRefusedError(
        'iCloud did not offer MOVE or UIDPLUS, so the message cannot be moved safely. Nothing ' +
          'was changed.',
      );
    }
    const copied = await session.messageCopy(uid, destination, { uid: true });
    const newUid = copied === false ? undefined : copied.uidMap?.get(ref.uid);
    if (newUid === undefined) {
      // The copy may still have landed: say so, so a retry doesn't make a second one.
      throw new WriteRefusedError(
        `iCloud did not confirm the copy to "${destination}", so the original was left in ` +
          'place. A copy may already be there: check that folder before trying again.',
      );
    }
    // Copy confirmed: remove the original. UIDPLUS is checked above, so imapflow issues
    // `UID EXPUNGE <uid>` for this one message.
    const removed = await session.messageDelete(uid, { uid: true });
    if (!removed) {
      throw new WriteRefusedError(
        `The message was copied to "${destination}" but the original could not be removed, so ` +
          'it is now in both folders.',
      );
    }
    return { folder: destination, uid: newUid };
  });
}

/** Save a draft to the Drafts folder with `\Draft` (and `\Seen`, as Mail does). Never sent. */
export async function saveDraft(
  session: ImapWriteSession,
  draftsFolder: string,
  spec: DraftSpec,
): Promise<MoveResult> {
  const content = buildDraft(spec);
  let saved: Awaited<ReturnType<ImapWriteSession['append']>>;
  try {
    saved = await session.append(draftsFolder, content, ['\\Draft', '\\Seen']);
  } catch (error) {
    if (wasRefused(error)) throw error;
    throw new UnconfirmedWriteError(
      `iCloud did not confirm the draft; it may or may not have been saved to "${draftsFolder}". ` +
        'Look for it there with mail_search_messages before trying again, because saving it ' +
        'again would add a second copy.',
      { cause: error },
    );
  }
  if (saved === false) {
    throw new WriteRefusedError(
      'iCloud did not save the draft. Check Drafts with mail_search_messages before trying again.',
    );
  }
  return { folder: saved.destination || draftsFolder, uid: saved.uid ?? null };
}

/** What a reply needs from the original. */
export interface ReplySource {
  ref: MessageRef;
  messageId: string | null;
  references: string | null;
  replyTo: Address[];
  to: Address[];
  cc: Address[];
  body: string;
}

const QUOTE_MAX_CHARS = 10_000;

export async function replySource(
  session: ImapSession,
  folder: string,
  uid: number,
): Promise<ReplySource> {
  const ref = await messageRef(session, folder, uid);
  const full = await readMessage(session, folder, uid, QUOTE_MAX_CHARS);
  const headers = await withReadOnlyMailbox(session, folder, () =>
    session.fetchOne(String(uid), { uid: true, headers: ['references'] }, { uid: true }),
  );
  const raw = headers === false ? '' : (headers.headers?.toString('utf8') ?? '');
  const references = /^references:\s*([\s\S]*)$/im.exec(raw)?.[1]?.replace(/\s+/g, ' ').trim();
  return {
    ref,
    messageId: full.messageId,
    references: references === undefined || references === '' ? null : references,
    replyTo: full.replyTo,
    to: full.to,
    cc: full.cc,
    body: full.body,
  };
}
