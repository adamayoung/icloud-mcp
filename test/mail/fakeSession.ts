import { Readable } from 'node:stream';
import type { FetchMessageObject, ListResponse, SearchObject } from 'imapflow';
import { vi } from 'vitest';
import type { ImapWriteSession } from '../../src/tools/mail/writeSession.js';

export interface FakeMailbox {
  messages: FetchMessageObject[];
  /** Decoded content of body parts, keyed by `${uid}:${part}`. */
  parts?: Record<string, string | Buffer>;
  /** `meta.charset` that download() reports for a part, keyed like `parts`. */
  charsets?: Record<string, string>;
  /** UIDs `search` returns. Defaults to every message. */
  searchResult?: number[];
  /** STATUS UIDVALIDITY. Defaults to 1. */
  uidValidity?: bigint;
  /** STATUS UIDNEXT. Defaults to the highest UID + 1. */
  uidNext?: number;
}

/**
 * In-memory stand-in for the read-only slice of ImapFlow. Records every mailbox open so tests can
 * assert they were all EXAMINE (readOnly) and released.
 */
export function createFakeSession(
  mailboxes: Record<string, FakeMailbox>,
  folders: ListResponse[] = [],
) {
  let current: string | undefined;
  const opens: { path: string; readOnly: boolean | undefined; released: boolean }[] = [];
  /** Every write command, in order, as `COMMAND mailbox args`. */
  const writes: string[] = [];
  /** Raw messages passed to APPEND. */
  const appended: string[] = [];
  const caps = new Map<string, boolean | number>([
    ['IMAP4rev1', true],
    ['IDLE', true],
    ['UIDPLUS', true],
  ]);

  const writable = () => {
    const open = opens.at(-1);
    if (open === undefined || open.released || open.readOnly !== false) {
      throw new Error('write outside a SELECTed (read-write) mailbox');
    }
    return box();
  };
  const nextUid = (b: FakeMailbox) => b.uidNext ?? Math.max(0, ...b.messages.map((m) => m.uid)) + 1;
  const copyTo = (uid: number, destination: string) => {
    const source = writable().messages.find((m) => m.uid === uid);
    const target = mailboxes[destination];
    if (source === undefined || target === undefined) return false as const;
    const newUid = nextUid(target);
    target.messages.push({ ...source, uid: newUid, seq: newUid, flags: new Set(source.flags) });
    target.uidNext = newUid + 1;
    return {
      path: current ?? '',
      destination,
      uidValidity: target.uidValidity ?? 1n,
      uidMap: new Map([[uid, newUid]]),
    };
  };

  const box = () => {
    if (current === undefined) throw new Error('no mailbox selected');
    const found = mailboxes[current];
    if (found === undefined) throw new Error(`unknown mailbox ${current}`);
    return found;
  };

  const session = {
    list: vi.fn(() => Promise.resolve(folders)),
    status: vi.fn((path: string) => {
      const found = mailboxes[path];
      if (found === undefined) {
        return Promise.reject(
          Object.assign(new Error(`Mailbox doesn't exist: ${path}`), { code: 'NotFound' }),
        );
      }
      return Promise.resolve({
        path,
        messages: found.messages.length,
        uidValidity: found.uidValidity ?? 1n,
        uidNext: found.uidNext ?? Math.max(0, ...found.messages.map((m) => m.uid)) + 1,
      });
    }),
    capabilities: caps,
    serverInfo: { name: 'Fake IMAP', vendor: 'Example', version: '1.0' },
    getMailboxLock: vi.fn((path: string, options?: { readOnly?: boolean }) => {
      if (mailboxes[path] === undefined) {
        return Promise.reject(
          Object.assign(new Error('Command failed'), {
            serverResponseCode: 'NONEXISTENT',
            responseText: 'Mailbox does not exist',
          }),
        );
      }
      const record = { path, readOnly: options?.readOnly, released: false };
      opens.push(record);
      current = path;
      return Promise.resolve({
        path,
        release: () => {
          record.released = true;
          current = undefined;
        },
      });
    }),
    search: vi.fn((_query: SearchObject) => {
      const b = box();
      return Promise.resolve(b.searchResult ?? b.messages.map((m) => m.uid));
    }),
    fetchAll: vi.fn((range: string) => {
      const wanted = new Set(
        range.split(',').flatMap((part) => {
          const [start = 0, end = start] = part.split(':').map(Number);
          return Array.from({ length: end - start + 1 }, (_, i) => start + i);
        }),
      );
      // Real servers answer in mailbox (ascending) order.
      return Promise.resolve(
        box()
          .messages.filter((m) => wanted.has(m.uid))
          .sort((a, b) => a.uid - b.uid),
      );
    }),
    fetchOne: vi.fn((uid: string) => {
      const found = box().messages.find((m) => m.uid === Number(uid));
      return Promise.resolve(found ?? false);
    }),
    download: vi.fn((uid: string, part?: string, options?: { maxBytes?: number }) => {
      const key = `${uid}:${part ?? ''}`;
      const text = box().parts?.[key];
      return Promise.resolve(
        text === undefined
          ? {}
          : {
              meta: { charset: box().charsets?.[key] },
              // imapflow cuts the decoded content at maxBytes without saying so.
              content: Readable.from([Buffer.from(text).subarray(0, options?.maxBytes)]),
            },
      );
    }),
    messageFlagsAdd: vi.fn((uid: string, flags: string[]) => {
      const m = writable().messages.find((x) => x.uid === Number(uid));
      writes.push(`STORE ${current} ${uid} +${flags.join(' ')}`);
      if (m === undefined) return Promise.resolve(false);
      for (const f of flags) m.flags?.add(f);
      return Promise.resolve(true);
    }),
    messageFlagsRemove: vi.fn((uid: string, flags: string[]) => {
      const m = writable().messages.find((x) => x.uid === Number(uid));
      writes.push(`STORE ${current} ${uid} -${flags.join(' ')}`);
      if (m === undefined) return Promise.resolve(false);
      for (const f of flags) m.flags?.delete(f);
      return Promise.resolve(true);
    }),
    messageMove: vi.fn((uid: string, destination: string) => {
      writes.push(`MOVE ${current} ${uid} ${destination}`);
      const copied = copyTo(Number(uid), destination);
      if (copied !== false) {
        const b = writable();
        b.messages = b.messages.filter((m) => m.uid !== Number(uid));
      }
      return Promise.resolve(copied);
    }),
    messageCopy: vi.fn((uid: string, destination: string) => {
      writes.push(`COPY ${current} ${uid} ${destination}`);
      return Promise.resolve(copyTo(Number(uid), destination));
    }),
    messageDelete: vi.fn((uid: string, options?: { uid?: boolean }) => {
      writes.push(`EXPUNGE ${current} ${uid} uid=${String(options?.uid === true)}`);
      const b = writable();
      b.messages = b.messages.filter((m) => m.uid !== Number(uid));
      return Promise.resolve(true);
    }),
    append: vi.fn((path: string, content: string, flags: string[]) => {
      writes.push(`APPEND ${path} ${flags.join(' ')}`);
      const target = mailboxes[path];
      if (target === undefined) return Promise.resolve(false);
      const uid = nextUid(target);
      target.messages.push(message(uid, { flags: new Set(flags) }));
      target.uidNext = uid + 1;
      appended.push(content);
      return Promise.resolve({ destination: path, uid, uidValidity: target.uidValidity ?? 1n });
    }),
    logout: vi.fn(() => Promise.resolve()),
    close: vi.fn(),
  };

  return {
    session: session as unknown as ImapWriteSession & typeof session,
    opens,
    writes,
    appended,
    capabilities: caps,
  };
}

export function message(
  uid: number,
  overrides: Partial<FetchMessageObject> = {},
): FetchMessageObject {
  return {
    seq: uid,
    uid,
    flags: new Set(),
    size: 1000,
    internalDate: new Date(Date.UTC(2026, 10, uid)),
    envelope: {
      subject: `Message ${uid}`,
      from: [{ name: 'Alice', address: 'alice@example.com' }],
      to: [{ address: 'me@icloud.com' }],
      messageId: `<${uid}@example.com>`,
    },
    bodyStructure: { type: 'text/plain', parameters: { charset: 'utf-8' } },
    ...overrides,
  };
}
