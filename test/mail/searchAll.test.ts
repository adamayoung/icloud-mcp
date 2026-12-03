import type { ListResponse } from 'imapflow';
import { describe, expect, it } from 'vitest';
import {
  MAX_MATCHES_PER_FOLDER,
  searchAllFolders,
  selectFolders,
  toSequenceSet,
  type SearchAllCriteria,
} from '../../src/tools/mail/searchAll.js';
import type { Folder } from '../../src/tools/mail/operations.js';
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

  it('limits to named folders, allows Trash when named, and reports unknown ones', () => {
    const { scope, unknownFolders } = selectFolders(all, {
      folders: ['Deleted Messages', 'Nope', 'Projects', 'INBOX', 'INBOX'],
    });
    expect(scope.map((f) => f.path)).toEqual(['INBOX', 'Deleted Messages']);
    expect(unknownFolders).toEqual(['Nope', 'Projects']);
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
      foldersNotSearched: [],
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

    const result = await searchAllFolders(session, criteria({ timeBudgetMs: 15_000 }), () => clock);

    expect(result.foldersSearched).toBe(2);
    expect(result.foldersNotSearched).toEqual(['Old/2019']);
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
