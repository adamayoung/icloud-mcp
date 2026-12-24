import type {
  FetchMessageObject,
  ListResponse,
  MessageAddressObject,
  MessageEnvelopeObject,
  SearchObject,
} from 'imapflow';
import { assertWithinLimit, MAX_ATTACHMENT_BYTES } from '../attachment/content.js';
import { analyseStructure, type AttachmentInfo, type BodySection, type TextPart } from './mime.js';
import { toSequenceSet } from './searchAll.js';
import { withReadOnlyMailbox, type ImapSession } from './session.js';
import { htmlToPlainText, stripHiddenMarkup, tidy, truncate } from './text.js';

/** Largest plain-text part we download, and the most HTML we convert, for one message body. */
const MAX_BODY_PART_BYTES = 2 * 1024 * 1024;

/**
 * Most we download for one message body, all its parts together. HTML may use all of it: the bulk
 * of a huge HTML mail is styles and embedded images, which are dropped before converting it.
 */
const MAX_BODY_BYTES = 10 * 1024 * 1024;

export interface Folder {
  path: string;
  name: string;
  delimiter: string;
  /** "\\Inbox", "\\Sent", "\\Drafts", "\\Trash", "\\Junk", "\\Archive"... when the server says so. */
  specialUse: string | null;
  subscribed: boolean;
  /** False for container-only folders that hold no messages (`\Noselect`). */
  selectable: boolean;
  messages: number | null;
  unseen: number | null;
}

export interface Address {
  name: string | null;
  address: string | null;
}

export interface MessageSummary {
  uid: number;
  subject: string | null;
  from: Address[];
  to: Address[];
  /** Date header, falling back to the server's received date. ISO 8601. */
  date: string | null;
  seen: boolean;
  flagged: boolean;
  answered: boolean;
  hasAttachments: boolean;
  size: number | null;
  messageId: string | null;
}

export interface SearchCriteria {
  folder: string;
  since?: string;
  before?: string;
  from?: string;
  to?: string;
  subject?: string;
  text?: string;
  unreadOnly?: boolean;
  flaggedOnly?: boolean;
  limit: number;
  offset: number;
}

export interface SearchPage {
  folder: string;
  total: number;
  offset: number;
  limit: number;
  /** Pass as `offset` to get the next page; null when this is the last one. */
  nextOffset: number | null;
  messages: MessageSummary[];
}

export interface FullMessage extends MessageSummary {
  folder: string;
  cc: Address[];
  bcc: Address[];
  replyTo: Address[];
  inReplyTo: string | null;
  /** What the body text was made from: `text/html` if any of it was converted from HTML. */
  bodyFormat: 'text/plain' | 'text/html' | 'none';
  body: string;
  /** Some of the text is missing: cut at `maxBodyChars`, or the message is too big to read whole. */
  bodyTruncated: boolean;
  attachments: AttachmentInfo[];
}

/** Thrown when a folder or message doesn't exist; tools turn it into a tool error. */
export class NotFoundError extends Error {
  override readonly name = 'NotFoundError';
}

/**
 * iCloud refused a SEARCH (NO or BAD), so we don't know what matches. imapflow resolves these to
 * `false`, which must never be read as "no messages".
 */
export class SearchRefusedError extends Error {
  override readonly name = 'SearchRefusedError';
  readonly code = 'SEARCH_REFUSED';
  constructor() {
    super('iCloud refused the mail search');
  }
}

/** iCloud didn't answer a STATUS for a folder that, as far as we know, exists. */
export class StatusFailedError extends Error {
  override readonly name = 'StatusFailedError';
  readonly code = 'STATUS_FAILED';
  constructor() {
    super('iCloud did not return the folder status');
  }
}

/** UIDs matching `query` in the open mailbox. Throws when iCloud refuses the search. */
export async function searchUids(session: ImapSession, query: SearchObject): Promise<number[]> {
  const found = await session.search(query, { uid: true });
  if (!Array.isArray(found)) throw new SearchRefusedError();
  return found;
}

export async function listFolders(session: ImapSession): Promise<Folder[]> {
  const entries: ListResponse[] = await session.list({
    statusQuery: { messages: true, unseen: true },
  });
  return entries
    .map((entry) => {
      return {
        path: entry.path,
        name: entry.name,
        delimiter: entry.delimiter,
        specialUse: entry.specialUse ?? null,
        subscribed: entry.subscribed,
        selectable: isSelectable(entry),
        messages: entry.status?.messages ?? null,
        unseen: entry.status?.unseen ?? null,
      };
    })
    .sort((a, b) => a.path.localeCompare(b.path));
}

/** Whether a listed folder can hold messages, rather than only other folders. */
function isSelectable(entry: ListResponse): boolean {
  const flags = [...entry.flags].map((f) => f.toLowerCase());
  return !flags.includes('\\noselect') && !flags.includes('\\nonexistent');
}

/** Build an IMAP SEARCH from the tool's criteria. Dates are compared by day, as IMAP does. */
export function toSearchQuery(criteria: SearchCriteria): SearchObject {
  const query: SearchObject = {};
  if (criteria.since !== undefined) query.since = criteria.since;
  if (criteria.before !== undefined) query.before = criteria.before;
  if (criteria.from !== undefined) query.from = criteria.from;
  if (criteria.to !== undefined) query.to = criteria.to;
  if (criteria.subject !== undefined) query.subject = criteria.subject;
  if (criteria.text !== undefined) query.text = criteria.text;
  if (criteria.unreadOnly === true) query.seen = false;
  if (criteria.flaggedOnly === true) query.flagged = true;
  if (Object.keys(query).length === 0) query.all = true;
  return query;
}

export const SUMMARY_FETCH = {
  uid: true,
  envelope: true,
  flags: true,
  internalDate: true,
  size: true,
  bodyStructure: true,
} as const;

/** Most matches `searchMessages` reads the received date of to put them in order. */
export const MAX_DATE_SORTED = 5000;

/**
 * Order matching UIDs newest first by received date (INTERNALDATE). UID order alone is wrong for
 * filed mail: a folder's UIDs follow the order messages were moved into it, not when they arrived.
 * Past `MAX_DATE_SORTED` matches it falls back to UID order rather than read every date.
 */
async function newestFirst(session: ImapSession, found: number[]): Promise<number[]> {
  const byUid = found.slice().sort((a, b) => b - a);
  if (byUid.length < 2 || byUid.length > MAX_DATE_SORTED) return byUid;
  const fetched = await session.fetchAll(
    toSequenceSet(byUid),
    { uid: true, internalDate: true },
    { uid: true },
  );
  const received = new Map<number, number>();
  for (const m of fetched) {
    const time = m.internalDate === undefined ? NaN : new Date(m.internalDate).getTime();
    if (!Number.isNaN(time)) received.set(m.uid, time);
  }
  // A message without a date sorts as the oldest; ties keep UID order.
  const timeOf = (uid: number) => received.get(uid) ?? -Infinity;
  return byUid.sort((a, b) => {
    const [ta, tb] = [timeOf(a), timeOf(b)];
    return ta === tb ? b - a : tb > ta ? 1 : -1;
  });
}

/** Newest first by received date, paged with `offset`/`limit`. */
export async function searchMessages(
  session: ImapSession,
  criteria: SearchCriteria,
): Promise<SearchPage> {
  return withReadOnlyMailbox(session, criteria.folder, async () => {
    const found = await searchUids(session, toSearchQuery(criteria));
    const uids = await newestFirst(session, found);
    const page = uids.slice(criteria.offset, criteria.offset + criteria.limit);

    let messages: MessageSummary[] = [];
    if (page.length > 0) {
      const fetched = await session.fetchAll(page.join(','), SUMMARY_FETCH, { uid: true });
      const order = new Map(page.map((uid, i) => [uid, i]));
      messages = fetched
        .map(toSummary)
        .sort((a, b) => (order.get(a.uid) ?? 0) - (order.get(b.uid) ?? 0));
    }

    const end = criteria.offset + page.length;
    return {
      folder: criteria.folder,
      total: uids.length,
      offset: criteria.offset,
      limit: criteria.limit,
      nextOffset: end < uids.length ? end : null,
      messages,
    };
  });
}

export async function readMessage(
  session: ImapSession,
  folder: string,
  uid: number,
  maxBodyChars: number,
): Promise<FullMessage> {
  return withReadOnlyMailbox(session, folder, async () => {
    const message = await session.fetchOne(String(uid), SUMMARY_FETCH, { uid: true });
    if (message === false) throw new NotFoundError(`No message with UID ${uid} in "${folder}"`);

    const layout = analyseStructure(message.bodyStructure);
    const { bodyFormat, body, incomplete } = await readBody(
      session,
      uid,
      layout.body,
      maxBodyChars,
    );
    const cut = truncate(body, maxBodyChars);
    const envelope: MessageEnvelopeObject = message.envelope ?? {};
    return {
      ...toSummary(message),
      folder,
      cc: addresses(envelope.cc),
      bcc: addresses(envelope.bcc),
      replyTo: addresses(envelope.replyTo),
      inReplyTo: envelope.inReplyTo ?? null,
      bodyFormat,
      body: cut.text,
      bodyTruncated: cut.truncated || incomplete,
      attachments: layout.attachments,
    };
  });
}

/**
 * The body as text: each section's plain rendering, or its HTML converted to text when there is no
 * plain one or it's blank. `incomplete` says text was left out because of the size limits. Stops
 * once there is more than `maxChars`, since the caller cuts it there.
 */
async function readBody(
  session: ImapSession,
  uid: number,
  sections: BodySection[],
  maxChars: number,
): Promise<{ bodyFormat: FullMessage['bodyFormat']; body: string; incomplete: boolean }> {
  let budget = MAX_BODY_BYTES;
  // Converting HTML is slow enough to hold up other requests, so all parts share one allowance.
  let markup = MAX_BODY_PART_BYTES;
  let incomplete = false;

  const read = async (parts: TextPart[]): Promise<string> => {
    const texts: string[] = [];
    let length = 0;
    for (const part of parts) {
      if (length > maxChars) break;
      if (budget <= 0) {
        incomplete = true;
        break;
      }
      const html = part.type === 'text/html';
      const limit = html ? budget : Math.min(budget, MAX_BODY_PART_BYTES);
      const raw = await downloadText(session, uid, part, limit);
      budget -= raw.bytes;
      if (raw.cut) incomplete = true;
      let source = raw.text;
      if (html) {
        if (source.length > markup) {
          const kept = truncate(stripHiddenMarkup(source), markup);
          source = kept.text;
          if (kept.truncated) incomplete = true;
        }
        markup -= source.length;
      }
      const text = html ? htmlToPlainText(source) : tidy(source);
      if (text === '') continue;
      texts.push(text);
      length += text.length;
    }
    return texts.join('\n\n');
  };

  const texts: string[] = [];
  let length = 0;
  let usedHtml = false;
  for (const section of sections) {
    if (length > maxChars) break;
    let text = await read(section.plain);
    if (text === '' && section.html.length > 0) {
      usedHtml = true;
      text = await read(section.html);
    }
    if (text === '') continue;
    texts.push(text);
    length += text.length;
  }
  const bodyFormat = sections.length === 0 ? 'none' : usedHtml ? 'text/html' : 'text/plain';
  return { bodyFormat, body: texts.join('\n\n'), incomplete };
}

/** A folder's UID counters, read with STATUS (the folder isn't selected). */
export interface MailboxState {
  path: string;
  /** UIDVALIDITY as a string (it's a 32-bit unsigned value; imapflow gives a bigint). */
  uidValidity: string;
  /** The UID the next message to arrive will get. */
  uidNext: number;
  messages: number | null;
}

export async function mailboxState(session: ImapSession, path: string): Promise<MailboxState> {
  const missing = () =>
    new NotFoundError(
      `Folder "${path}" does not exist or has no UIDs. Use mail_list_folders to see valid paths.`,
    );
  let status: Awaited<ReturnType<ImapSession['status']>>;
  try {
    status = await session.status(path, { messages: true, uidNext: true, uidValidity: true });
  } catch (error) {
    // imapflow confirms a failed STATUS with LIST and throws code "NotFound" if it's missing.
    if ((error as { code?: unknown } | null)?.code === 'NotFound') throw missing();
    throw error;
  }
  if (status === false || status.uidNext === undefined || status.uidValidity === undefined) {
    // imapflow also gives false when STATUS failed for a folder that exists. That is iCloud's
    // answer for a container that can't hold messages, but otherwise a failure, not a wrong path.
    const folder = (await session.list()).find((f) => f.path === path);
    if (folder !== undefined && !isSelectable(folder)) throw missing();
    throw new StatusFailedError();
  }
  return {
    path,
    uidValidity: status.uidValidity.toString(),
    uidNext: status.uidNext,
    messages: status.messages ?? null,
  };
}

export interface NewMessage {
  uid: number;
  subject: string | null;
  from: Address[];
  date: string | null;
  seen: boolean;
  hasAttachments: boolean;
  /** The message has a List-Id header, so it came from a mailing list. */
  mailingList: boolean;
}

/**
 * Messages with `fromUid <= uid < toUid` (UIDs that arrived between two `uidNext` readings),
 * newest first, at most `limit` of them. Envelope and flags only, never bodies.
 */
export async function messagesInUidRange(
  session: ImapSession,
  path: string,
  fromUid: number,
  toUid: number,
  limit: number,
): Promise<{ total: number; messages: NewMessage[] }> {
  if (toUid <= fromUid) return { total: 0, messages: [] };
  return withReadOnlyMailbox(session, path, async () => {
    const found = await searchUids(session, { uid: `${fromUid}:${toUid - 1}` });
    // `n:m` can match the highest UID even when it's outside the range, so filter again.
    const uids = found.filter((u) => u >= fromUid && u < toUid).sort((a, b) => b - a);
    const page = uids.slice(0, limit);
    if (page.length === 0) return { total: uids.length, messages: [] };
    const fetched = await session.fetchAll(
      page.join(','),
      { ...SUMMARY_FETCH, headers: ['list-id'] },
      { uid: true },
    );
    const messages = fetched
      .map((m) => {
        const summary = toSummary(m);
        return {
          uid: summary.uid,
          subject: summary.subject,
          from: summary.from,
          date: summary.date,
          seen: summary.seen,
          hasAttachments: summary.hasAttachments,
          mailingList: /^list-id:/im.test(m.headers?.toString('utf8') ?? ''),
        };
      })
      .sort((a, b) => b.uid - a.uid);
    return { total: uids.length, messages };
  });
}

export async function listAttachments(
  session: ImapSession,
  folder: string,
  uid: number,
): Promise<AttachmentInfo[]> {
  return withReadOnlyMailbox(session, folder, async () => {
    const message = await session.fetchOne(
      String(uid),
      { uid: true, bodyStructure: true },
      { uid: true },
    );
    if (message === false) throw new NotFoundError(`No message with UID ${uid} in "${folder}"`);
    return analyseStructure(message.bodyStructure).attachments;
  });
}

/**
 * The most base64 grows data in mail: 4 characters for 3 bytes, plus a CRLF per line. Lines are
 * usually 76 characters (a ratio of 1.368); this allows for senders that wrap at 60 (1.378).
 */
const MAX_BASE64_RATIO = 62 / 45;

/** One attachment's bytes, decoded from its transfer encoding, with what the structure says about it. */
export interface DownloadedAttachment {
  info: AttachmentInfo;
  charset: string | null;
  data: Buffer;
}

/**
 * Download one attachment part (one listed by `listAttachments`), read-only. Refuses parts that
 * aren't attachments and anything over `maxBytes` decoded, before or while downloading.
 */
export async function downloadAttachment(
  session: ImapSession,
  folder: string,
  uid: number,
  part: string,
  maxBytes = MAX_ATTACHMENT_BYTES,
): Promise<DownloadedAttachment> {
  return withReadOnlyMailbox(session, folder, async () => {
    const message = await session.fetchOne(
      String(uid),
      { uid: true, bodyStructure: true },
      { uid: true },
    );
    if (message === false) throw new NotFoundError(`No message with UID ${uid} in "${folder}"`);
    const info = analyseStructure(message.bodyStructure).attachments.find((a) => a.part === part);
    if (info === undefined) {
      throw new NotFoundError(
        `Message ${uid} has no attachment with part "${part}". Use mail_get_attachments to list them.`,
      );
    }
    // The structure gives the encoded size. Only refuse on it when the attachment must be over
    // the limit; the exact check is on the decoded bytes below.
    const encodedLimit = Math.ceil(maxBytes * MAX_BASE64_RATIO);
    if (info.size !== null && info.size > encodedLimit) {
      assertWithinLimit(Math.floor(info.size / MAX_BASE64_RATIO), maxBytes);
    }
    const download = await session.download(String(uid), part, {
      uid: true,
      maxBytes: encodedLimit,
      // Leave text attachments as bytes; the caller decodes them with their charset.
      decodeText: false,
    });
    if (download.content === undefined) {
      throw new NotFoundError(`Part "${part}" of message ${uid} could not be downloaded.`);
    }
    const chunks: Buffer[] = [];
    let length = 0;
    for await (const chunk of download.content) {
      const buffer = typeof chunk === 'string' ? Buffer.from(chunk) : (chunk as Buffer);
      length += buffer.length;
      if (length > maxBytes) {
        download.content.destroy();
        assertWithinLimit(length, maxBytes);
      }
      chunks.push(buffer);
    }
    return { info, charset: download.meta.charset ?? null, data: Buffer.concat(chunks) };
  });
}

/** Charsets imapflow decodes only once it has the whole part (its `getDecoder`). */
const BUFFERED_CHARSET = /^jis|^iso-?2022-?jp|^euc-?jp/;

/**
 * Download up to `maxBytes` of one text part, decoded from its transfer encoding and charset.
 * `cut` says the part was longer than that.
 */
async function downloadText(
  session: ImapSession,
  uid: number,
  part: TextPart,
  maxBytes: number,
): Promise<{ text: string; bytes: number; cut: boolean }> {
  // One byte over the limit, to tell a part that just fits from one that was cut.
  const download = await session.download(String(uid), part.part, {
    uid: true,
    maxBytes: maxBytes + 1,
  });
  if (download.content === undefined) return { text: '', bytes: 0, cut: false };
  const chunks: Buffer[] = [];
  for await (const chunk of download.content) {
    chunks.push(typeof chunk === 'string' ? Buffer.from(chunk) : (chunk as Buffer));
  }
  const data = Buffer.concat(chunks);
  // For format=flowed and Japanese text imapflow limits what goes into the decoder, and the text
  // that comes out can be shorter. Go by the size on the server there: it may say "cut" for a
  // part that just fitted, but never the reverse.
  const limitedBeforeDecoding =
    download.meta.flowed === true || BUFFERED_CHARSET.test(part.charset ?? '');
  const cut =
    data.length > maxBytes || (limitedBeforeDecoding && part.size !== null && part.size > maxBytes);
  return { text: data.subarray(0, maxBytes).toString('utf8'), bytes: data.length, cut };
}

export function toSummary(message: FetchMessageObject): MessageSummary {
  const envelope: MessageEnvelopeObject = message.envelope ?? {};
  const flags = message.flags ?? new Set<string>();
  return {
    uid: message.uid,
    subject: envelope.subject ?? null,
    from: addresses(envelope.from),
    to: addresses(envelope.to),
    date: isoDate(envelope.date) ?? isoDate(message.internalDate),
    seen: flags.has('\\Seen'),
    flagged: flags.has('\\Flagged'),
    answered: flags.has('\\Answered'),
    hasAttachments: analyseStructure(message.bodyStructure).attachments.length > 0,
    size: message.size ?? null,
    messageId: envelope.messageId ?? null,
  };
}

function addresses(list: MessageAddressObject[] | undefined): Address[] {
  return (list ?? []).map((a) => ({ name: a.name || null, address: a.address || null }));
}

function isoDate(value: Date | string | undefined): string | null {
  if (value === undefined) return null;
  const date = value instanceof Date ? value : new Date(value);
  return Number.isNaN(date.getTime()) ? null : date.toISOString();
}
