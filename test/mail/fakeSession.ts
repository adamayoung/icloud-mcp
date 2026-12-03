import { Readable } from 'node:stream';
import type { FetchMessageObject, ListResponse, SearchObject } from 'imapflow';
import { vi } from 'vitest';
import type { ImapSession } from '../../src/tools/mail/session.js';

export interface FakeMailbox {
  messages: FetchMessageObject[];
  /** Decoded text of body parts, keyed by `${uid}:${part}`. */
  parts?: Record<string, string>;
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
    capabilities: new Map<string, boolean | number>([
      ['IMAP4rev1', true],
      ['IDLE', true],
    ]),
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
    download: vi.fn((uid: string, part?: string) => {
      const text = box().parts?.[`${uid}:${part ?? ''}`];
      return Promise.resolve(
        text === undefined ? {} : { meta: {}, content: Readable.from([Buffer.from(text)]) },
      );
    }),
    logout: vi.fn(() => Promise.resolve()),
    close: vi.fn(),
  };

  return { session: session as unknown as ImapSession & typeof session, opens };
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
