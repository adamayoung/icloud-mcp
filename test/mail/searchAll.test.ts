import type { ListResponse } from 'imapflow';
import { describe, expect, it, vi } from 'vitest';
import {
  MAX_CONNECTIONS,
  MAX_MATCHES_PER_FOLDER,
  searchAllFolders,
  selectFolders,
  toSequenceSet,
  type SearchAllCriteria,
} from '../../src/tools/mail/searchAll.js';
import type { Folder } from '../../src/tools/mail/operations.js';
import type { ImapSession } from '../../src/tools/mail/session.js';
import { createFakeSession, message } from './fakeSession.js';

const entry = (
  path: string,
  messages: number,
  extra: Partial<ListResponse> = {},
  unseen = 0,
): ListResponse => ({
  path,
  pathAsListed: path,
  name: path.split('/').pop() ?? path,
  delimiter: '/',
  parent: [],
  parentPath: '',
  flags: new Set(),
  listed: true,
  subscribed: true,
  status: { path, messages, unseen },
  ...extra,
});

const folder = (path: string, extra: Partial<Folder> = {}): Folder => ({
  path,
  name: path,
  delimiter: '/',
  specialUse: null,
  subscribed: true,
  selectable: true,
  messages: 1,
  unseen: 0,
  ...extra,
});

const criteria = (overrides: Partial<SearchAllCriteria> = {}): SearchAllCriteria => ({
  limit: 25,
  offset: 0,
  timeBudgetMs: 25_000,
  ...overrides,
});

/** received on 2026-11-<day> */
const on = (uid: number, day: number) =>
  message(uid, { internalDate: new Date(Date.UTC(2026, 10, day)) });

describe('toSequenceSet', () => {
  it('collapses runs and drops duplicates', () => {
    expect(toSequenceSet([9, 1, 2, 3, 7, 10, 3])).toBe('1:3,7,9:10');
    expect(toSequenceSet([5])).toBe('5');
    expect(toSequenceSet([])).toBe('');
  });
});

describe('selectFolders', () => {
  const all = [
    folder('Archive'),
    folder('Deleted Messages', { specialUse: '\\Trash' }),
    folder('Junk', { specialUse: '\\Junk' }),
    folder('INBOX', { specialUse: '\\Inbox' }),
    folder('Projects', { selectable: false }),
    folder('Projects/Alpha'),
    folder('Projects/Beta'),
    folder('Projects Old'),
  ];

  it('searches the inbox first and skips Trash, Junk and unselectable folders by default', () => {
    const { scope } = selectFolders(all, {});
    expect(scope.map((f) => f.path)).toEqual([
      'INBOX',
      'Archive',
      'Projects Old',
      'Projects/Alpha',
      'Projects/Beta',
    ]);
  });

  it('includes Trash and Junk on request', () => {
    const { scope } = selectFolders(all, { includeTrashAndJunk: true });
    expect(scope.map((f) => f.path)).toContain('Deleted Messages');
    expect(scope.map((f) => f.path)).toContain('Junk');
  });

  it('excludes folders and their subfolders, not siblings sharing a prefix', () => {
    const { scope } = selectFolders(all, { excludeFolders: ['Projects', 'Archive'] });
    expect(scope.map((f) => f.path)).toEqual(['INBOX', 'Projects Old']);
  });

  it('limits to named folders and their subfolders, allows Trash and reports unknown ones', () => {
    const { scope, unknownFolders } = selectFolders(all, {
      folders: ['Deleted Messages', 'Nope', 'Projects', 'INBOX', 'INBOX', 'Projects/Beta'],
    });
    expect(scope.map((f) => f.path)).toEqual([
      'INBOX',
      'Deleted Messages',
      'Projects/Alpha',
      'Projects/Beta',
    ]);
    expect(unknownFolders).toEqual(['Nope']);
  });

  it('orders Inbox, Sent and Archive first, then the largest folders', () => {
    const { scope } = selectFolders(
      [
        folder('A small', { messages: 3 }),
        folder('Sent Messages', { specialUse: '\\Sent', messages: 1 }),
        folder('Z big', { messages: 900 }),
        folder('Archive', { specialUse: '\\Archive', messages: 2 }),
        folder('INBOX', { specialUse: '\\Inbox', messages: 1 }),
        folder('M medium', { messages: 50 }),
        folder('B small', { messages: 3 }),
      ],
      {},
    );
    expect(scope.map((f) => f.path)).toEqual([
      'INBOX',
      'Sent Messages',
      'Archive',
      'Z big',
      'M medium',
      'A small',
      'B small',
    ]);
  });
});

describe('searchAllFolders', () => {
  const setup = () =>
    createFakeSession(
      {
        INBOX: { messages: [on(1, 1), on(2, 5), on(3, 9)], searchResult: [1, 3] },
        Archive: { messages: [on(10, 2), on(11, 7)] },
        Empty: { messages: [] },
        Trash: { messages: [on(50, 20)] },
        'Old/2019': { messages: [on(4, 3)], searchResult: [] },
      },
      [
        entry('INBOX', 3, { specialUse: '\\Inbox' }),
        entry('Archive', 2, { specialUse: '\\Archive' }),
        entry('Empty', 0),
        entry('Trash', 1, { specialUse: '\\Trash' }),
        entry('Old/2019', 1),
      ],
    );

  it('merges matches from every folder newest first, opening each read-only', async () => {
    const { session, opens } = setup();

    const result = await searchAllFolders(session, criteria({ from: 'alice' }));

    expect(session.search).toHaveBeenCalledWith({ from: 'alice' }, { uid: true });
    expect(result.messages.map((m) => [m.folder, m.uid])).toEqual([
      ['INBOX', 3],
      ['Archive', 11],
      ['Archive', 10],
      ['INBOX', 1],
    ]);
    expect(result.messages[0]).toMatchObject({ folder: 'INBOX', uid: 3, subject: 'Message 3' });
    expect(result).toMatchObject({
      total: 4,
      nextOffset: null,
      complete: true,
      foldersSearched: 3,
      foldersSkippedEmpty: 1,
      foldersNotSearched: { count: 0, topLevel: [] },
      failedFolders: [],
      cappedFolders: [],
    });
    expect(result.note).toBeUndefined();
    expect(opens.every((o) => o.readOnly === true && o.released)).toBe(true);
    expect(opens.map((o) => o.path)).not.toContain('Trash');
    expect(opens.map((o) => o.path)).not.toContain('Empty');
  });

  it('pages across folders', async () => {
    const { session } = setup();
    const first = await searchAllFolders(session, criteria({ limit: 3 }));
    expect(first.messages.map((m) => m.uid)).toEqual([3, 11, 10]);
    expect(first.nextOffset).toBe(3);
    const second = await searchAllFolders(session, criteria({ limit: 3, offset: 3 }));
    expect(second.messages.map((m) => m.uid)).toEqual([1]);
    expect(second.nextOffset).toBeNull();
  });

  it('skips folders with nothing unread when only unread mail is wanted', async () => {
    const { session, opens } = createFakeSession(
      { INBOX: { messages: [on(1, 1)] }, Read: { messages: [on(2, 2)] } },
      [entry('INBOX', 1, {}, 1), entry('Read', 1, {}, 0)],
    );
    const result = await searchAllFolders(session, criteria({ unreadOnly: true }));
    expect(opens.map((o) => o.path)).toEqual(['INBOX', 'INBOX']);
    expect(result).toMatchObject({ foldersSearched: 1, foldersSkippedEmpty: 1 });
  });

  it('stops at the time budget and returns partial results with a note', async () => {
    const { session } = setup();
    let clock = 0;
    session.search.mockImplementation(() => {
      clock += 10_000;
      return Promise.resolve([1, 3]);
    });

    const result = await searchAllFolders(session, criteria({ timeBudgetMs: 15_000 }), {
      now: () => clock,
    });

    expect(result.foldersSearched).toBe(2);
    expect(result.foldersNotSearched).toEqual({
      count: 1,
      topLevel: [{ folder: 'Old', count: 1 }],
    });
    expect(result.complete).toBe(false);
    expect(result.note).toMatch(/1 folder\(s\) not searched/);
    expect(result.messages.length).toBeGreaterThan(0);
  });

  it('keeps going when one folder fails', async () => {
    const { session } = setup();
    session.search.mockRejectedValueOnce(new Error('BAD'));
    const result = await searchAllFolders(session, criteria());
    expect(result.failedFolders).toEqual(['INBOX']);
    expect(result.complete).toBe(false);
    expect(result.messages.map((m) => m.folder)).toEqual(['Archive', 'Archive']);
  });

  it('lists a folder whose search iCloud refused as failed, not as searched', async () => {
    const { session } = setup();
    session.search.mockResolvedValueOnce(false as unknown as number[]);
    const result = await searchAllFolders(session, criteria());
    expect(result).toMatchObject({ failedFolders: ['INBOX'], foldersSearched: 2, complete: false });
  });

  it('gives up after repeated failures and rethrows auth failures at once', async () => {
    const { session } = setup();
    session.search.mockRejectedValue(new Error('socket closed'));
    await expect(searchAllFolders(session, criteria())).rejects.toThrow('socket closed');

    const auth = setup();
    auth.session.search.mockRejectedValueOnce(
      Object.assign(new Error('auth'), { authenticationFailed: true }),
    );
    await expect(searchAllFolders(auth.session, criteria())).rejects.toThrow('auth');
  });

  it('caps very large folders to their newest matches and says so', async () => {
    const many = Array.from({ length: MAX_MATCHES_PER_FOLDER + 5 }, (_, i) => on(i + 1, 1));
    const { session } = createFakeSession({ Big: { messages: many } }, [entry('Big', many.length)]);
    const result = await searchAllFolders(session, criteria({ limit: 1 }));
    expect(result.total).toBe(MAX_MATCHES_PER_FOLDER + 5);
    expect(result.cappedFolders).toEqual([{ folder: 'Big', matches: MAX_MATCHES_PER_FOLDER + 5 }]);
    expect(result.complete).toBe(false);
    expect(result.note).toMatch(/more than 500 matches/);
    expect(session.fetchAll).toHaveBeenCalledWith(
      `6:${MAX_MATCHES_PER_FOLDER + 5}`,
      { uid: true, internalDate: true },
      { uid: true },
    );
  });
});

describe('searchAllFolders in parallel', () => {
  const many = (n: number) => {
    const boxes: Record<string, { messages: ReturnType<typeof on>[] }> = {};
    const list: ListResponse[] = [];
    for (let i = 1; i <= n; i += 1) {
      const path = `Work/F${String(i).padStart(2, '0')}`;
      boxes[path] = { messages: [on(i, (i % 28) + 1)] };
      list.push(entry(path, 1));
    }
    return { boxes, list };
  };
  /** Makes every search wait a tick so sessions really interleave. */
  const slow = (session: ReturnType<typeof createFakeSession>['session']) => {
    const original = session.search.getMockImplementation();
    session.search.mockImplementation(
      (...args: Parameters<NonNullable<typeof original>>) =>
        new Promise((resolve) => setTimeout(() => resolve(original!(...args)), 1)),
    );
    return session;
  };

  it('spreads folders over extra connections and logs every one out', async () => {
    const { boxes, list } = many(40);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const extras = Array.from({ length: 4 }, () => createFakeSession(boxes, list));
    extras.forEach((e) => slow(e.session));
    let next = 0;
    const openSession = vi.fn(() => {
      const e = extras[next];
      next += 1;
      return e === undefined ? Promise.reject(new Error('no more')) : Promise.resolve(e.session);
    });

    const result = await searchAllFolders(primary.session, criteria({ limit: 50 }), {
      openSession,
    });

    expect(openSession).toHaveBeenCalledTimes(4);
    expect(result).toMatchObject({ complete: true, foldersSearched: 40, total: 40 });
    expect(result.connections).toBe(5);
    expect(result.messages).toHaveLength(40);
    for (const e of extras) {
      expect(e.opens.length).toBeGreaterThan(0);
      expect(e.opens.every((o) => o.readOnly === true && o.released)).toBe(true);
      // imapflow LISTs a folder before selecting it unless the session has listed already.
      expect(e.session.list).toHaveBeenCalledTimes(1);
    }
    await vi.waitFor(() => extras.forEach((e) => expect(e.session.logout).toHaveBeenCalled()));
    // The caller closes the primary session itself.
    expect(primary.session.logout).not.toHaveBeenCalled();
    const searched = [primary, ...extras].flatMap((e) => e.opens.map((o) => o.path));
    expect(new Set(searched).size).toBe(40);
  });

  it('never uses more than the connection limit, the main one included', async () => {
    const { boxes, list } = many(200);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const openSession = vi.fn(() =>
      Promise.resolve(slow(createFakeSession(boxes, list).session) as ImapSession),
    );
    const result = await searchAllFolders(primary.session, criteria(), { openSession });
    expect(openSession).toHaveBeenCalledTimes(MAX_CONNECTIONS - 1);
    expect(result).toMatchObject({
      complete: true,
      foldersSearched: 200,
      connections: MAX_CONNECTIONS,
    });
  });

  it('spreads fetching the results over the connections, keeping the merged order', async () => {
    const { boxes, list } = many(20);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const extra = createFakeSession(boxes, list);
    slow(extra.session);
    const result = await searchAllFolders(primary.session, criteria(), {
      openSession: () => Promise.resolve(extra.session),
      maxConnections: 2,
    });
    const summaryFetches = (fake: typeof primary) =>
      fake.session.fetchAll.mock.calls.filter(
        (args) => 'envelope' in ((args as unknown[])[1] as object),
      ).length;
    expect(summaryFetches(primary)).toBeGreaterThan(0);
    expect(summaryFetches(extra)).toBeGreaterThan(0);
    expect(summaryFetches(primary) + summaryFetches(extra)).toBe(20);
    expect(result.messages.map((m) => m.uid)).toEqual(Array.from({ length: 20 }, (_, i) => 20 - i));
  });

  it('reports an auth failure while fetching the results', async () => {
    const { boxes, list } = many(5);
    const { session } = createFakeSession(boxes, list);
    const fetchAll = session.fetchAll.getMockImplementation();
    session.fetchAll.mockImplementation((...args) =>
      'envelope' in ((args as unknown[])[1] as object)
        ? Promise.reject(Object.assign(new Error('auth'), { authenticationFailed: true }))
        : fetchAll!(...args),
    );
    await expect(searchAllFolders(session, criteria())).rejects.toThrow('auth');
  });

  it('opens no extra connections for a handful of folders', async () => {
    const { boxes, list } = many(5);
    const { session } = createFakeSession(boxes, list);
    const openSession = vi.fn<() => Promise<ImapSession>>();
    const result = await searchAllFolders(session, criteria(), { openSession });
    expect(openSession).not.toHaveBeenCalled();
    expect(result).toMatchObject({ complete: true, connections: 1, foldersSearched: 5 });
  });

  it('carries on with fewer connections when extras cannot connect', async () => {
    const { boxes, list } = many(40);
    const { session } = createFakeSession(boxes, list);
    const openSession = vi.fn(() => Promise.reject(new Error('too many connections')));
    const result = await searchAllFolders(session, criteria(), { openSession });
    expect(openSession).toHaveBeenCalledTimes(4);
    expect(result).toMatchObject({ complete: true, connections: 1, foldersSearched: 40 });
  });

  it('does not wait for a connection that is still connecting once the work is done', async () => {
    const { boxes, list } = many(40);
    const { session } = createFakeSession(boxes, list);
    const late = createFakeSession(boxes, list);
    let connected: (s: ImapSession) => void = () => undefined;
    const openSession = () => new Promise<ImapSession>((resolve) => (connected = resolve));
    const result = await searchAllFolders(session, criteria(), { openSession, maxConnections: 2 });
    expect(result).toMatchObject({ complete: true, connections: 1, foldersSearched: 40 });
    connected(late.session);
    await vi.waitFor(() => expect(late.session.logout).toHaveBeenCalled());
    expect(late.opens).toEqual([]);
  });

  it('leaves the folders to other connections when one connection dies', async () => {
    const { boxes, list } = many(40);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const dead = createFakeSession(boxes, list);
    dead.session.search.mockRejectedValue(new Error('socket closed'));
    const result = await searchAllFolders(primary.session, criteria({ limit: 50 }), {
      openSession: () => Promise.resolve(dead.session),
      maxConnections: 2,
    });
    expect(result.failedFolders).toHaveLength(3);
    expect(result.foldersSearched).toBe(37);
    expect(result.foldersNotSearched.count).toBe(0);
    expect(result.complete).toBe(false);
  });

  it('fetches the results on another connection when the main one drops at the end', async () => {
    const { boxes, list } = many(10);
    const primary = createFakeSession(boxes, list);
    const extra = createFakeSession(boxes, list);
    slow(extra.session);
    // The main connection takes one folder and drops while the other searches the rest.
    const dropped = () => Promise.reject(new Error('Connection not available'));
    primary.session.search.mockImplementation(async () => {
      primary.session.getMailboxLock.mockImplementation(dropped);
      await vi.waitFor(() => expect(extra.opens).toHaveLength(9));
      return dropped();
    });
    const result = await searchAllFolders(primary.session, criteria(), {
      openSession: () => Promise.resolve(extra.session),
      maxConnections: 2,
    });
    expect(result.failedFolders).toHaveLength(1);
    expect(result).toMatchObject({ foldersSearched: 9, complete: false, connections: 2 });
    expect(result.messages).toHaveLength(9);
  });

  it('tries the next connection when the chosen one drops before the results', async () => {
    const { boxes, list } = many(10);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const extra = createFakeSession(boxes, list);
    slow(extra.session);
    const fetchAll = primary.session.fetchAll.getMockImplementation();
    primary.session.fetchAll.mockImplementation((...args) =>
      // Only the second pass asks for envelopes.
      'envelope' in ((args as unknown[])[1] as object)
        ? Promise.reject(new Error('Connection not available'))
        : fetchAll!(...args),
    );
    const result = await searchAllFolders(primary.session, criteria(), {
      openSession: () => Promise.resolve(extra.session),
      maxConnections: 2,
    });
    expect(result).toMatchObject({ complete: true, connections: 2 });
    expect(result.messages).toHaveLength(10);
  });

  it('reports what it found when its only connection gives up part way', async () => {
    const { boxes, list } = many(6);
    const { session } = createFakeSession(boxes, list);
    const original = session.search.getMockImplementation();
    let calls = 0;
    session.search.mockImplementation((...args: Parameters<NonNullable<typeof original>>) => {
      calls += 1;
      if (calls === 1 && original) return original(...args);
      return Promise.reject(new Error('cannot examine'));
    });
    const result = await searchAllFolders(session, criteria());
    expect(result).toMatchObject({ foldersSearched: 1, total: 1, complete: false });
    expect(result.failedFolders).toHaveLength(3);
    expect(result.foldersNotSearched.count).toBe(2);
    expect(result.messages).toHaveLength(1);
  });

  it('fails when every connection gives up before searching anything', async () => {
    const { boxes, list } = many(6);
    const { session } = createFakeSession(boxes, list);
    session.search.mockRejectedValue(new Error('socket closed'));
    await expect(searchAllFolders(session, criteria())).rejects.toThrow('socket closed');
  });

  it('stops every connection on an auth failure', async () => {
    const { boxes, list } = many(40);
    const primary = createFakeSession(boxes, list);
    slow(primary.session);
    const extra = createFakeSession(boxes, list);
    extra.session.search.mockRejectedValue(
      Object.assign(new Error('auth'), { authenticationFailed: true }),
    );
    await expect(
      searchAllFolders(primary.session, criteria(), {
        openSession: () => Promise.resolve(extra.session),
        maxConnections: 2,
      }),
    ).rejects.toThrow('auth');
    expect(primary.opens.length).toBeLessThan(40);
  });

  it('groups folders not reached by top-level folder', async () => {
    const { session } = createFakeSession(
      {
        INBOX: { messages: [on(1, 1)] },
        'Work/A': { messages: [on(2, 1)] },
        'Work/B': { messages: [on(3, 1)] },
        Receipts: { messages: [on(4, 1)] },
      },
      [entry('INBOX', 9), entry('Work/A', 3), entry('Work/B', 2), entry('Receipts', 1)],
    );
    let clock = 0;
    session.search.mockImplementation(() => {
      clock += 30_000;
      return Promise.resolve([]);
    });
    const result = await searchAllFolders(session, criteria(), { now: () => clock });
    expect(result.foldersSearched).toBe(1);
    expect(result.foldersNotSearched).toEqual({
      count: 3,
      topLevel: [
        { folder: 'Work', count: 2 },
        { folder: 'Receipts', count: 1 },
      ],
    });
  });
});
