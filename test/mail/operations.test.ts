import type { ListResponse, MessageStructureObject } from 'imapflow';
import { describe, expect, it } from 'vitest';
import {
  downloadAttachment,
  listAttachments,
  listFolders,
  mailboxState,
  messagesInUidRange,
  NotFoundError,
  readMessage,
  MAX_DATE_SORTED,
  searchMessages,
  SearchRefusedError,
  StatusFailedError,
  toSearchQuery,
  type SearchCriteria,
} from '../../src/tools/mail/operations.js';
import { createFakeSession, message } from './fakeSession.js';

const folderEntry = (path: string, extra: Partial<ListResponse> = {}): ListResponse => ({
  path,
  pathAsListed: path,
  name: path.split('/').pop() ?? path,
  delimiter: '/',
  parent: [],
  parentPath: '',
  flags: new Set(),
  listed: true,
  subscribed: true,
  ...extra,
});

const criteria = (overrides: Partial<SearchCriteria> = {}): SearchCriteria => ({
  folder: 'INBOX',
  limit: 25,
  offset: 0,
  ...overrides,
});

describe('listFolders', () => {
  it('maps folders with counts, special use and selectability, sorted by path', async () => {
    const { session } = createFakeSession({}, [
      folderEntry('Sent Messages', {
        specialUse: '\\Sent',
        status: { path: 'Sent Messages', messages: 10, unseen: 0 },
      }),
      folderEntry('INBOX', {
        specialUse: '\\Inbox',
        status: { path: 'INBOX', messages: 42, unseen: 3 },
      }),
      folderEntry('Archive', { flags: new Set(['\\Noselect']) }),
    ]);

    const folders = await listFolders(session);

    expect(session.list).toHaveBeenCalledWith({ statusQuery: { messages: true, unseen: true } });
    expect(folders.map((f) => f.path)).toEqual(['Archive', 'INBOX', 'Sent Messages']);
    expect(folders[1]).toEqual({
      path: 'INBOX',
      name: 'INBOX',
      delimiter: '/',
      specialUse: '\\Inbox',
      subscribed: true,
      selectable: true,
      messages: 42,
      unseen: 3,
    });
    expect(folders[0]).toMatchObject({ selectable: false, messages: null, unseen: null });
  });
});

describe('toSearchQuery', () => {
  it('lists everything when there are no filters', () => {
    expect(toSearchQuery(criteria())).toEqual({ all: true });
  });

  it('maps every filter', () => {
    expect(
      toSearchQuery(
        criteria({
          since: '2026-11-01',
          before: '2026-12-01',
          from: 'alice',
          to: 'me',
          subject: 'invoice',
          text: 'paid',
          unreadOnly: true,
          flaggedOnly: true,
        }),
      ),
    ).toEqual({
      since: '2026-11-01',
      before: '2026-12-01',
      from: 'alice',
      to: 'me',
      subject: 'invoice',
      text: 'paid',
      seen: false,
      flagged: true,
    });
  });

  it('ignores false boolean filters', () => {
    expect(toSearchQuery(criteria({ unreadOnly: false, flaggedOnly: false }))).toEqual({
      all: true,
    });
  });
});

describe('searchMessages', () => {
  const inbox = () =>
    createFakeSession({
      INBOX: {
        messages: [1, 2, 3, 4, 5].map((uid) =>
          message(uid, uid === 4 ? { flags: new Set(['\\Seen', '\\Flagged']) } : {}),
        ),
      },
    });

  it('returns the newest page first, opened read-only, and releases the lock', async () => {
    const { session, opens } = inbox();

    const page = await searchMessages(session, criteria({ limit: 2 }));

    expect(opens).toEqual([{ path: 'INBOX', readOnly: true, released: true }]);
    expect(session.search).toHaveBeenCalledWith({ all: true }, { uid: true });
    expect(session.fetchAll).toHaveBeenCalledWith('5,4', expect.any(Object), { uid: true });
    expect(page).toMatchObject({ folder: 'INBOX', total: 5, offset: 0, limit: 2, nextOffset: 2 });
    expect(page.messages.map((m) => m.uid)).toEqual([5, 4]);
    expect(page.messages[1]).toMatchObject({ seen: true, flagged: true, answered: false });
    expect(page.messages[0]).toEqual({
      uid: 5,
      subject: 'Message 5',
      from: [{ name: 'Alice', address: 'alice@example.com' }],
      to: [{ name: null, address: 'me@icloud.com' }],
      date: '2026-11-05T00:00:00.000Z',
      seen: false,
      flagged: false,
      answered: false,
      hasAttachments: false,
      size: 1000,
      messageId: '<5@example.com>',
    });
  });

  it('orders by received date, not UID, so filed mail comes newest first', async () => {
    // UIDs follow the order mail was moved into a folder, not when it arrived.
    const day = (d: number) => new Date(Date.UTC(2026, 6, d));
    const { session } = createFakeSession({
      INBOX: {
        messages: [
          message(1, { internalDate: day(21) }),
          message(2, { internalDate: day(30) }),
          message(3, { internalDate: day(24) }),
          message(4, { internalDate: day(24) }),
        ],
      },
    });

    const first = await searchMessages(session, criteria({ limit: 3 }));
    expect(first.messages.map((m) => m.uid)).toEqual([2, 4, 3]);
    expect(first.nextOffset).toBe(3);
    const rest = await searchMessages(session, criteria({ limit: 3, offset: 3 }));
    expect(rest.messages.map((m) => m.uid)).toEqual([1]);
  });

  it('falls back to UID order past the date-sorting limit', async () => {
    const uids = Array.from({ length: MAX_DATE_SORTED + 1 }, (_, i) => i + 1);
    const { session } = createFakeSession({
      INBOX: { messages: [message(1), message(2)], searchResult: uids },
    });
    const page = await searchMessages(session, criteria({ limit: 2, offset: MAX_DATE_SORTED - 1 }));
    expect(page.total).toBe(MAX_DATE_SORTED + 1);
    expect(page.messages.map((m) => m.uid)).toEqual([2, 1]);
    expect(session.fetchAll).toHaveBeenCalledTimes(1);
  });

  it('pages to the end', async () => {
    const { session } = inbox();
    const page = await searchMessages(session, criteria({ limit: 2, offset: 4 }));
    expect(page.messages.map((m) => m.uid)).toEqual([1]);
    expect(page.nextOffset).toBeNull();
  });

  it('does not fetch when nothing matches', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [], searchResult: [] } });
    const page = await searchMessages(session, criteria({ subject: 'nope' }));
    expect(page).toMatchObject({ total: 0, nextOffset: null, messages: [] });
    expect(session.fetchAll).not.toHaveBeenCalled();
  });

  it('fails instead of reporting no messages when iCloud refuses the search', async () => {
    const { session, opens } = inbox();
    // What imapflow gives for a NO or BAD answer.
    session.search.mockResolvedValueOnce(false as unknown as number[]);
    await expect(searchMessages(session, criteria())).rejects.toBeInstanceOf(SearchRefusedError);
    expect(opens[0]?.released).toBe(true);
  });

  it('releases the lock when the search fails', async () => {
    const { session, opens } = inbox();
    session.search.mockRejectedValueOnce(new Error('boom'));
    await expect(searchMessages(session, criteria())).rejects.toThrow('boom');
    expect(opens[0]?.released).toBe(true);
  });
});

describe('readMessage', () => {
  it('returns headers, the plain-text body and attachments', async () => {
    const { session, opens } = createFakeSession({
      INBOX: {
        messages: [
          message(7, {
            flags: new Set(['\\Answered']),
            envelope: {
              subject: 'Invoice',
              date: new Date('2026-11-20T09:30:00Z'),
              from: [{ name: 'Shop', address: 'billing@shop.example' }],
              to: [{ address: 'me@icloud.com' }],
              cc: [{ name: 'Bob', address: 'bob@example.com' }],
              replyTo: [{ address: 'support@shop.example' }],
              inReplyTo: '<prev@shop.example>',
              messageId: '<7@shop.example>',
            },
            bodyStructure: {
              type: 'multipart/mixed',
              childNodes: [
                {
                  part: '1',
                  type: 'multipart/alternative',
                  childNodes: [
                    { part: '1.1', type: 'text/plain' },
                    { part: '1.2', type: 'text/html' },
                  ],
                },
                {
                  part: '2',
                  type: 'application/pdf',
                  size: 2048,
                  disposition: 'attachment',
                  dispositionParameters: { filename: 'invoice.pdf' },
                },
              ],
            },
          }),
        ],
        parts: { '7:1.1': 'Hi,\r\n\r\n\r\n\r\nYour invoice is attached.\r\n', '7:1.2': '<p>x</p>' },
      },
    });

    const result = await readMessage(session, 'INBOX', 7, 20_000);

    expect(opens).toEqual([{ path: 'INBOX', readOnly: true, released: true }]);
    expect(session.download).toHaveBeenCalledTimes(1);
    expect(session.download).toHaveBeenCalledWith('7', '1.1', {
      uid: true,
      maxBytes: expect.any(Number),
    });
    expect(result).toMatchObject({
      folder: 'INBOX',
      uid: 7,
      subject: 'Invoice',
      date: '2026-11-20T09:30:00.000Z',
      answered: true,
      hasAttachments: true,
      cc: [{ name: 'Bob', address: 'bob@example.com' }],
      bcc: [],
      replyTo: [{ name: null, address: 'support@shop.example' }],
      inReplyTo: '<prev@shop.example>',
      bodyFormat: 'text/plain',
      body: 'Hi,\n\nYour invoice is attached.',
      bodyTruncated: false,
    });
    expect(result.attachments).toEqual([
      expect.objectContaining({ part: '2', filename: 'invoice.pdf', size: 2048 }),
    ]);
  });

  it('converts HTML-only mail to text', async () => {
    const { session } = createFakeSession({
      INBOX: {
        messages: [message(3, { bodyStructure: { type: 'text/html' } })],
        parts: { '3:1': '<div><b>Hello</b> <i>there</i></div><script>evil()</script>' },
      },
    });
    const result = await readMessage(session, 'INBOX', 3, 20_000);
    expect(result).toMatchObject({ bodyFormat: 'text/html', body: 'Hello there' });
  });

  it('falls back to HTML when the plain part is empty', async () => {
    const { session } = createFakeSession({
      INBOX: {
        messages: [
          message(3, {
            bodyStructure: {
              type: 'multipart/alternative',
              childNodes: [
                { part: '1', type: 'text/plain' },
                { part: '2', type: 'text/html' },
              ],
            },
          }),
        ],
        parts: { '3:1': '  \r\n', '3:2': '<p>Real body</p>' },
      },
    });
    const result = await readMessage(session, 'INBOX', 3, 20_000);
    expect(result).toMatchObject({ bodyFormat: 'text/html', body: 'Real body' });
  });

  it('truncates long bodies', async () => {
    const { session } = createFakeSession({
      INBOX: { messages: [message(1)], parts: { '1:1': 'x'.repeat(500) } },
    });
    const result = await readMessage(session, 'INBOX', 1, 100);
    expect(result.body).toHaveLength(100);
    expect(result.bodyTruncated).toBe(true);
  });

  it('reads text on both sides of an attachment, in order', async () => {
    const { session } = createFakeSession({
      INBOX: {
        messages: [
          message(1, {
            bodyStructure: {
              type: 'multipart/mixed',
              childNodes: [
                { part: '1', type: 'text/plain' },
                { part: '2', type: 'image/jpeg', disposition: 'inline' },
                { part: '3', type: 'text/html' },
                { part: '4', type: 'text/plain' },
              ],
            },
          }),
        ],
        parts: { '1:1': 'Before', '1:3': '<p>After</p>', '1:4': 'List footer' },
      },
    });
    const result = await readMessage(session, 'INBOX', 1, 20_000);
    expect(result).toMatchObject({
      body: 'Before\n\nAfter\n\nList footer',
      bodyFormat: 'text/html',
      bodyTruncated: false,
    });
    expect(result.attachments.map((a) => a.part)).toEqual(['2']);
  });

  it('stops downloading once it has more text than was asked for', async () => {
    const { session } = createFakeSession({
      INBOX: {
        messages: [
          message(1, {
            bodyStructure: {
              type: 'multipart/mixed',
              childNodes: [
                { part: '1', type: 'text/plain' },
                { part: '2', type: 'text/plain' },
              ],
            },
          }),
        ],
        parts: { '1:1': 'x'.repeat(200), '1:2': 'more' },
      },
    });
    const result = await readMessage(session, 'INBOX', 1, 100);
    expect(result).toMatchObject({ body: 'x'.repeat(100), bodyTruncated: true });
    expect(session.download).toHaveBeenCalledTimes(1);
  });

  describe('with a body over the size limits', () => {
    const MB = 1024 * 1024;
    const read = (type: string, content: string, extra: Partial<MessageStructureObject> = {}) => {
      const { session } = createFakeSession({
        INBOX: {
          messages: [message(1, { bodyStructure: { type, ...extra } })],
          parts: { '1:1': content },
        },
      });
      return { session, result: readMessage(session, 'INBOX', 1, 20_000) };
    };

    it('finds the text behind a huge style block and embedded images', async () => {
      const html =
        `<style>${'a{color:red}'.repeat(MB / 4)}</style><p>Hello</p>` +
        `<img src="data:image/png;base64,${'A'.repeat(3 * MB)}"><p>there</p>`;
      expect(await read('text/html', html).result).toMatchObject({
        body: 'Hello\n\nthere',
        bodyTruncated: false,
      });
    });

    it('says so when the text is out of reach', async () => {
      const html = `<style>${'a'.repeat(11 * MB)}</style><p>Hello</p>`;
      expect(await read('text/html', html).result).toMatchObject({ body: '', bodyTruncated: true });
    });

    it('says so when plain text is cut, even if little of it is left to show', async () => {
      const over = `Hi${' '.repeat(2 * MB)}the rest`;
      expect(await read('text/plain', over).result).toMatchObject({
        body: 'Hi',
        bodyTruncated: true,
      });
      const fits = `Hi${' '.repeat(2 * MB - 2)}`;
      expect(await read('text/plain', fits).result).toMatchObject({
        body: 'Hi',
        bodyTruncated: false,
      });
    });

    it('goes by the size on the server for Japanese text, which is cut before decoding', async () => {
      const { result } = read('text/plain', 'short', {
        parameters: { charset: 'ISO-2022-JP' },
        size: 3 * MB,
      });
      expect(await result).toMatchObject({ body: 'short', bodyTruncated: true });
    });
  });

  it('reports no body for attachment-only mail', async () => {
    const { session } = createFakeSession({
      INBOX: {
        messages: [
          message(1, {
            bodyStructure: { type: 'image/jpeg', disposition: 'attachment', size: 10 },
          }),
        ],
      },
    });
    const result = await readMessage(session, 'INBOX', 1, 100);
    expect(result).toMatchObject({ bodyFormat: 'none', body: '', hasAttachments: true });
    expect(session.download).not.toHaveBeenCalled();
  });

  it('throws NotFoundError for an unknown UID', async () => {
    const { session, opens } = createFakeSession({ INBOX: { messages: [] } });
    await expect(readMessage(session, 'INBOX', 99, 100)).rejects.toBeInstanceOf(NotFoundError);
    expect(opens[0]?.released).toBe(true);
  });
});

describe('listAttachments', () => {
  it('returns attachment metadata without downloading anything', async () => {
    const { session } = createFakeSession({
      Archive: {
        messages: [
          message(2, {
            bodyStructure: {
              type: 'multipart/mixed',
              childNodes: [
                { part: '1', type: 'text/plain' },
                {
                  part: '2',
                  type: 'image/jpeg',
                  size: 99,
                  disposition: 'attachment',
                  dispositionParameters: { filename: 'photo.jpg' },
                },
              ],
            },
          }),
        ],
      },
    });
    const attachments = await listAttachments(session, 'Archive', 2);
    expect(attachments).toEqual([
      {
        part: '2',
        filename: 'photo.jpg',
        mimeType: 'image/jpeg',
        size: 99,
        disposition: 'attachment',
        contentId: null,
      },
    ]);
    expect(session.fetchOne).toHaveBeenCalledWith(
      '2',
      { uid: true, bodyStructure: true },
      { uid: true },
    );
    expect(session.download).not.toHaveBeenCalled();
  });

  it('throws NotFoundError for an unknown UID', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [] } });
    await expect(listAttachments(session, 'INBOX', 1)).rejects.toBeInstanceOf(NotFoundError);
  });
});

describe('downloadAttachment', () => {
  const MB = 1024 * 1024;
  /** An attachment of `bytes`, sized as base64 in 76-character lines with CRLF. */
  const attached = (bytes: number) =>
    createFakeSession({
      INBOX: {
        messages: [
          message(1, {
            bodyStructure: {
              type: 'application/pdf',
              disposition: 'attachment',
              size: Math.ceil(bytes / 57) * 78,
            },
          }),
        ],
        parts: { '1:1': Buffer.alloc(bytes) },
      },
    }).session;

  it('accepts an attachment of exactly the limit despite base64 line breaks', async () => {
    const result = await downloadAttachment(attached(10 * MB), 'INBOX', 1, '1');
    expect(result.data.length).toBe(10 * MB);
  });

  it('refuses one just over the limit, and a much bigger one without downloading it', async () => {
    await expect(downloadAttachment(attached(10 * MB + 1), 'INBOX', 1, '1')).rejects.toThrow(
      /over the 10.0 MB limit/,
    );
    const big = attached(11 * MB);
    await expect(downloadAttachment(big, 'INBOX', 1, '1')).rejects.toThrow(/over the 10.0 MB/);
    expect(big.download).not.toHaveBeenCalled();
  });
});

describe('mailboxState', () => {
  it('reads UID counters with STATUS without selecting the folder', async () => {
    const { session, opens } = createFakeSession({
      INBOX: { messages: [message(3), message(7)], uidValidity: 1234567890123n },
    });
    expect(await mailboxState(session, 'INBOX')).toEqual({
      path: 'INBOX',
      uidValidity: '1234567890123',
      uidNext: 8,
      messages: 2,
    });
    expect(opens).toHaveLength(0);
  });

  it('turns a missing folder into NotFoundError', async () => {
    const { session } = createFakeSession({});
    await expect(mailboxState(session, 'Nope')).rejects.toBeInstanceOf(NotFoundError);
  });

  it('does not call a folder missing when STATUS just failed', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [] } }, [folderEntry('INBOX')]);
    session.status.mockResolvedValueOnce(false as never);
    await expect(mailboxState(session, 'INBOX')).rejects.toBeInstanceOf(StatusFailedError);
  });

  it('still explains a folder that only holds other folders', async () => {
    const { session } = createFakeSession({}, [
      folderEntry('Projects', { flags: new Set(['\\Noselect']) }),
    ]);
    session.status.mockResolvedValueOnce(false as never);
    await expect(mailboxState(session, 'Projects')).rejects.toBeInstanceOf(NotFoundError);
  });
});

describe('messagesInUidRange', () => {
  const list = (uid: number) =>
    message(uid, { headers: Buffer.from('List-ID: <news.example.com>\r\n\r\n') });

  it('lists only UIDs in [from, to), newest first, read-only, with a mailing-list flag', async () => {
    const { session, opens } = createFakeSession({
      INBOX: { messages: [message(4), list(5), message(6), message(9)] },
    });
    const result = await messagesInUidRange(session, 'INBOX', 5, 9, 10);
    expect(result.total).toBe(2);
    expect(result.messages.map((m) => [m.uid, m.mailingList])).toEqual([
      [6, false],
      [5, true],
    ]);
    expect(session.search).toHaveBeenCalledWith({ uid: '5:8' }, { uid: true });
    expect(opens).toEqual([{ path: 'INBOX', readOnly: true, released: true }]);
    expect(Object.keys(result.messages[0] ?? {})).not.toContain('body');
  });

  it('caps at limit but counts everything', async () => {
    const { session } = createFakeSession({
      INBOX: { messages: [message(1), message(2), message(3)] },
    });
    const result = await messagesInUidRange(session, 'INBOX', 1, 4, 2);
    expect(result.total).toBe(3);
    expect(result.messages.map((m) => m.uid)).toEqual([3, 2]);
  });

  it('fails when iCloud refuses the search', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [message(1)] } });
    session.search.mockResolvedValueOnce(false as unknown as number[]);
    await expect(messagesInUidRange(session, 'INBOX', 1, 2, 10)).rejects.toBeInstanceOf(
      SearchRefusedError,
    );
  });

  it('does nothing for an empty range', async () => {
    const { session, opens } = createFakeSession({ INBOX: { messages: [message(1)] } });
    expect(await messagesInUidRange(session, 'INBOX', 5, 5, 10)).toEqual({
      total: 0,
      messages: [],
    });
    expect(opens).toHaveLength(0);
  });
});
