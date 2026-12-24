import {
  listFolders,
  searchUids,
  SUMMARY_FETCH,
  toSearchQuery,
  toSummary,
  type Folder,
  type MessageSummary,
  type SearchCriteria,
} from './operations.js';
import { withReadOnlyMailbox, type ImapSession } from './session.js';

/**
 * Matches dated per folder before the merge. Only the newest (highest UID) are kept beyond this,
 * which bounds both memory and the length of the FETCH command line we send.
 */
export const MAX_MATCHES_PER_FOLDER = 500;

/** Give up on the search after this many folders fail in a row: the connection is likely gone. */
const MAX_CONSECUTIVE_FAILURES = 3;

/** Folders skipped unless named in `folders` or `includeTrashAndJunk` is set. */
const NOISY_SPECIAL_USE = new Set(['\\trash', '\\junk']);

export interface SearchAllCriteria extends Omit<SearchCriteria, 'folder'> {
  /** Only search these folder paths. Overrides the default Trash/Junk exclusion. */
  folders?: string[];
  /** Skip these folders and everything under them. */
  excludeFolders?: string[];
  includeTrashAndJunk?: boolean;
  /** Stop starting new folders after this long and return what was found so far. */
  timeBudgetMs: number;
}

export interface FolderMessage extends MessageSummary {
  folder: string;
}

export interface SearchAllResult {
  /** Matches across every folder searched (a lower bound when `complete` is false). */
  total: number;
  offset: number;
  limit: number;
  nextOffset: number | null;
  messages: FolderMessage[];
  /** True when every folder in scope was searched and nothing was capped. */
  complete: boolean;
  foldersSearched: number;
  /** Folders in scope that LIST-STATUS showed had nothing that could match, so weren't opened. */
  foldersSkippedEmpty: number;
  /**
   * In scope but not reached before the time budget ran out: how many, grouped by top-level
   * folder (a top-level path passed in `folders` searches everything under it).
   */
  foldersNotSearched: NotSearched;
  /** Folders whose search failed. */
  failedFolders: string[];
  /** Paths given in `folders` that don't exist or can't hold messages. */
  unknownFolders: string[];
  /** Folders with more matches than were merged; only their newest matches are included. */
  cappedFolders: { folder: string; matches: number }[];
  /** IMAP connections that searched folders. */
  connections: number;
  elapsedMs: number;
  note?: string;
}

export interface NotSearched {
  count: number;
  topLevel: { folder: string; count: number }[];
}

interface Hit {
  folder: string;
  uid: number;
  received: number;
}

/**
 * Most IMAP connections one search uses, the caller's own included. iCloud searches one folder at
 * a time per connection and each folder costs a few round trips, so a handful of connections in
 * parallel cuts a ~170-folder search from about a minute to seconds. Nearly all of the time is
 * iCloud opening and searching each folder, so more connections shorten it almost in proportion
 * (15 at once were measured working). Kept well below that because iCloud caps connections per
 * account, and the user's own Mail apps hold some of them.
 */
export const MAX_CONNECTIONS = 10;

/**
 * Default time budget. Long enough for a slow day at iCloud, with room left to connect and fetch
 * the page before MCP clients give up on a call (60 seconds in the official SDKs).
 */
export const DEFAULT_TIME_BUDGET_SECONDS = 40;

/** Only open another connection for every this many folders still to search. */
const FOLDERS_PER_EXTRA_CONNECTION = 8;

export interface SearchAllOptions {
  /**
   * Opens another session with the same credentials, for searching folders in parallel. Extra
   * sessions that fail to open are ignored: the search carries on with fewer connections.
   */
  openSession?: () => Promise<ImapSession>;
  maxConnections?: number;
  now?: () => number;
}

interface Worker {
  session: ImapSession;
  consecutiveFailures: number;
  retired: boolean;
}

/**
 * Search every folder in scope and merge newest first by received date. IMAP has no
 * cross-folder search on iCloud (no MULTISEARCH), so each folder is opened and searched on its
 * own; up to `maxConnections` sessions take folders from a shared queue in parallel.
 *
 * Pass 1 opens each folder read-only, runs SEARCH and fetches only UID + INTERNALDATE for the
 * matches. Pass 2 fetches full summaries for just the requested page.
 */
export async function searchAllFolders(
  session: ImapSession,
  criteria: SearchAllCriteria,
  options: SearchAllOptions = {},
): Promise<SearchAllResult> {
  const now = options.now ?? Date.now;
  const started = now();
  const all = await listFolders(session);
  const { scope, unknownFolders } = selectFolders(all, criteria);

  let foldersSkippedEmpty = 0;
  const queue: Folder[] = [];
  for (const folder of scope) {
    if (couldNotMatch(folder, criteria)) foldersSkippedEmpty += 1;
    else queue.push(folder);
  }

  const query = toSearchQuery({ ...criteria, folder: '' });
  const hits: Hit[] = [];
  const failedFolders: string[] = [];
  const cappedFolders: SearchAllResult['cappedFolders'] = [];
  const notSearched: Folder[] = [];
  let foldersSearched = 0;
  let totalMatches = 0;
  let fatal: { error: unknown } | undefined;
  let lastFailure: { error: unknown } | undefined;

  const searchOne = async (worker: Worker, folder: Folder) => {
    const s = worker.session;
    const found = await withReadOnlyMailbox(s, folder.path, async () => {
      const uids = (await searchUids(s, query)).slice().sort((a, b) => b - a);
      const kept = uids.slice(0, MAX_MATCHES_PER_FOLDER);
      if (kept.length === 0) return { matches: 0, dated: [] as Hit[] };
      const fetched = await s.fetchAll(
        toSequenceSet(kept),
        { uid: true, internalDate: true },
        { uid: true },
      );
      const dated = fetched.map((m) => ({
        folder: folder.path,
        uid: m.uid,
        received: timeOf(m.internalDate),
      }));
      return { matches: uids.length, dated };
    });
    foldersSearched += 1;
    totalMatches += found.matches;
    hits.push(...found.dated);
    if (found.matches > found.dated.length) {
      cappedFolders.push({ folder: folder.path, matches: found.matches });
    }
  };

  const workers: Worker[] = [];
  const run = async (worker: Worker) => {
    workers.push(worker);
    for (;;) {
      if (fatal !== undefined || worker.retired) return;
      const folder = queue.shift();
      if (folder === undefined) return;
      if (now() - started >= criteria.timeBudgetMs) {
        notSearched.push(folder, ...queue.splice(0));
        return;
      }
      try {
        await searchOne(worker, folder);
        worker.consecutiveFailures = 0;
      } catch (error) {
        if (isAuthFailure(error)) {
          fatal ??= { error };
          return;
        }
        failedFolders.push(folder.path);
        lastFailure = { error };
        worker.consecutiveFailures += 1;
        // Several failures in a row: this connection is likely gone. Leave the rest to others,
        // including connections still being opened.
        if (worker.consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) {
          worker.retired = true;
          return;
        }
      }
    }
  };

  const active = new Set<Promise<void>>();
  const extras = openExtraSessions(options, queue.length);
  const primary = run({ session, consecutiveFailures: 0, retired: false });
  const helpers = extras.map(async (opening) => {
    const extra = await opening;
    // A connection that came up after the work ran out has nothing to do.
    if (extra === undefined || queue.length === 0 || fatal !== undefined) return;
    // Selecting a folder imapflow hasn't LISTed costs an extra LIST round trip each time, so
    // list once up front.
    try {
      await extra.list();
    } catch {
      return;
    }
    const running = run({ session: extra, consecutiveFailures: 0, retired: false });
    active.add(running);
    await running;
    active.delete(running);
  });

  let messages: FolderMessage[];
  let page: Hit[];
  try {
    await primary;
    while (active.size > 0) await Promise.all([...active]);
    // Only wait for connections still being opened if there is work left for them (every
    // connection so far gave up). Otherwise a slow connect would hold up the result.
    if (queue.length > 0 && fatal === undefined) await Promise.all(helpers);
    // Anything left means every connection gave up before reaching it.
    notSearched.push(...queue.splice(0));
    if (fatal !== undefined) throw fatal.error;
    // Every connection gave up without searching anything: report why rather than an empty result.
    if (foldersSearched === 0 && lastFailure !== undefined && workers.every((w) => w.retired)) {
      throw lastFailure.error;
    }

    hits.sort(
      (a, b) => b.received - a.received || a.folder.localeCompare(b.folder) || b.uid - a.uid,
    );
    page = hits.slice(criteria.offset, criteria.offset + criteria.limit);
    messages = await fetchPage(workers, page);
  } finally {
    closeSessions(extras);
  }

  const end = criteria.offset + page.length;
  const complete =
    notSearched.length === 0 && failedFolders.length === 0 && cappedFolders.length === 0;
  const order = new Map(scope.map((f, i) => [f.path, i]));
  const inScopeOrder = (paths: string[]) =>
    paths.sort((a, b) => (order.get(a) ?? 0) - (order.get(b) ?? 0));

  return {
    total: totalMatches,
    offset: criteria.offset,
    limit: criteria.limit,
    nextOffset: end < hits.length ? end : null,
    messages,
    complete,
    foldersSearched,
    foldersSkippedEmpty,
    foldersNotSearched: summarizeNotSearched(notSearched),
    failedFolders: inScopeOrder(failedFolders),
    unknownFolders,
    cappedFolders: cappedFolders.sort(
      (a, b) => (order.get(a.folder) ?? 0) - (order.get(b.folder) ?? 0),
    ),
    connections: workers.length,
    elapsedMs: now() - started,
    ...(complete ? {} : { note: noteFor(notSearched.length, failedFolders, cappedFolders) }),
  };
}

/** Start opening extra sessions for the parallel search; failures resolve to undefined. */
function openExtraSessions(
  options: SearchAllOptions,
  folders: number,
): Promise<ImapSession | undefined>[] {
  if (options.openSession === undefined) return [];
  const max = Math.max(1, options.maxConnections ?? MAX_CONNECTIONS);
  const count = Math.min(max - 1, Math.floor((folders - 1) / FOLDERS_PER_EXTRA_CONNECTION));
  const open = options.openSession;
  return Array.from({ length: Math.max(0, count) }, () => open().catch(() => undefined));
}

/**
 * Log out of every extra session. Ones still connecting are closed when they finish, without
 * holding up the result.
 */
function closeSessions(extras: Promise<ImapSession | undefined>[]): void {
  for (const opening of extras) {
    void opening.then(async (extra) => {
      if (extra === undefined) return;
      try {
        await extra.logout();
      } catch {
        extra.close();
      }
    });
  }
}

/** Which folders to search, Inbox first and then by path. */
export function selectFolders(
  all: Folder[],
  criteria: Pick<SearchAllCriteria, 'folders' | 'excludeFolders' | 'includeTrashAndJunk'>,
): { scope: Folder[]; unknownFolders: string[] } {
  const selectable = all.filter((f) => f.selectable);
  let scope: Folder[];
  const unknownFolders: string[] = [];

  if (criteria.folders !== undefined && criteria.folders.length > 0) {
    const chosen = new Set<Folder>();
    for (const path of new Set(criteria.folders)) {
      const found = all.filter((f) => isAtOrUnder(f, path));
      if (!found.some((f) => f.selectable)) unknownFolders.push(path);
      for (const f of found) if (f.selectable) chosen.add(f);
    }
    scope = [...chosen];
  } else {
    scope = selectable.filter(
      (f) =>
        criteria.includeTrashAndJunk === true ||
        !NOISY_SPECIAL_USE.has((f.specialUse ?? '').toLowerCase()),
    );
  }

  const excluded = criteria.excludeFolders ?? [];
  scope = scope.filter((f) => !excluded.some((x) => isAtOrUnder(f, x)));

  scope.sort(
    (a, b) =>
      priorityOf(a) - priorityOf(b) ||
      (b.messages ?? 0) - (a.messages ?? 0) ||
      a.path.localeCompare(b.path),
  );
  return { scope, unknownFolders: unknownFolders.sort() };
}

/**
 * Search order, so that running out of time loses the least likely folders: Inbox, Sent and
 * Archive first, then the rest largest first. Large folders going early also keeps one big
 * folder from finishing last on its own connection.
 */
function priorityOf(folder: Folder): number {
  if (folder.path.toUpperCase() === 'INBOX') return 0;
  const use = (folder.specialUse ?? '').toLowerCase();
  if (use === '\\sent') return 1;
  if (use === '\\archive') return 2;
  return 3;
}

function isAtOrUnder(folder: Folder, path: string): boolean {
  if (folder.path === path) return true;
  return folder.delimiter !== '' && folder.path.startsWith(`${path}${folder.delimiter}`);
}

/** Count of folders not reached, grouped by their top-level folder, biggest group first. */
function summarizeNotSearched(folders: Folder[]): NotSearched {
  const groups = new Map<string, number>();
  for (const f of folders) {
    const top = f.delimiter ? (f.path.split(f.delimiter)[0] ?? f.path) : f.path;
    groups.set(top, (groups.get(top) ?? 0) + 1);
  }
  return {
    count: folders.length,
    topLevel: [...groups]
      .map(([folder, count]) => ({ folder, count }))
      .sort((a, b) => b.count - a.count || a.folder.localeCompare(b.folder)),
  };
}

/** LIST-STATUS counts that rule a folder out without opening it. */
function couldNotMatch(folder: Folder, criteria: Pick<SearchAllCriteria, 'unreadOnly'>): boolean {
  if (folder.messages === 0) return true;
  return criteria.unreadOnly === true && folder.unseen === 0;
}

/**
 * Fetch the page's summaries, folders spread over every connection that works, keeping the merged
 * order. Opening a folder is the slow part, and a page can span as many folders as it has
 * messages. A connection that fails hands its folder back for the others and isn't used again; one
 * that dropped on its last search has only failed once, so it isn't known to be gone until then.
 */
async function fetchPage(workers: Worker[], page: Hit[]): Promise<FolderMessage[]> {
  if (page.length === 0) return [];
  const byFolder = new Map<string, number[]>();
  for (const hit of page) {
    const uids = byFolder.get(hit.folder) ?? [];
    uids.push(hit.uid);
    byFolder.set(hit.folder, uids);
  }
  const pending = [...byFolder];
  const summaries = new Map<string, MessageSummary>();
  let failure: unknown;

  const drain = async (session: ImapSession): Promise<ImapSession | undefined> => {
    for (let next = pending.shift(); next !== undefined; next = pending.shift()) {
      const [folder, uids] = next;
      try {
        await withReadOnlyMailbox(session, folder, async () => {
          const fetched = await session.fetchAll(toSequenceSet(uids), SUMMARY_FETCH, { uid: true });
          for (const m of fetched) summaries.set(`${folder}\u0000${m.uid}`, toSummary(m));
        });
      } catch (error) {
        if (isAuthFailure(error)) throw error;
        failure = error;
        pending.push(next);
        return undefined;
      }
    }
    return session;
  };

  // Healthiest first, so a short page doesn't start on a connection that just failed.
  let sessions = workers
    .toSorted((a, b) => a.consecutiveFailures - b.consecutiveFailures)
    .map((w) => w.session);
  // Usually one round. Another is needed when a connection fails after the others ran out of work.
  while (pending.length > 0) {
    if (sessions.length === 0) throw failure;
    const working = await Promise.all(sessions.map(drain));
    sessions = working.filter((s) => s !== undefined);
  }

  const messages: FolderMessage[] = [];
  for (const hit of page) {
    // A message deleted between the two passes just drops out of the page.
    const summary = summaries.get(`${hit.folder}\u0000${hit.uid}`);
    if (summary !== undefined) messages.push({ folder: hit.folder, ...summary });
  }
  return messages;
}

/** Compress UIDs into an IMAP sequence set ("1:3,7,9:10") to keep the command line short. */
export function toSequenceSet(uids: number[]): string {
  const sorted = [...new Set(uids)].sort((a, b) => a - b);
  const parts: string[] = [];
  let i = 0;
  while (i < sorted.length) {
    const start = sorted[i] as number;
    let end = start;
    while (i + 1 < sorted.length && sorted[i + 1] === end + 1) {
      end += 1;
      i += 1;
    }
    parts.push(start === end ? String(start) : `${start}:${end}`);
    i += 1;
  }
  return parts.join(',');
}

function timeOf(value: Date | string | undefined): number {
  if (value === undefined) return 0;
  const time = (value instanceof Date ? value : new Date(value)).getTime();
  return Number.isNaN(time) ? 0 : time;
}

function isAuthFailure(error: unknown): boolean {
  return (error as { authenticationFailed?: unknown } | null)?.authenticationFailed === true;
}

function noteFor(
  notSearched: number,
  failed: string[],
  capped: SearchAllResult['cappedFolders'],
): string {
  const parts: string[] = [];
  if (notSearched > 0) {
    parts.push(
      `Ran out of time with ${notSearched} folder(s) not searched (grouped by top-level ` +
        'folder in foldersNotSearched). Search those with `folders` (a top-level folder ' +
        'includes its subfolders), raise timeBudgetSeconds, or narrow the filters.',
    );
  }
  if (failed.length > 0) parts.push(`${failed.length} folder(s) could not be searched.`);
  if (capped.length > 0) {
    parts.push(
      `Some folders had more than ${MAX_MATCHES_PER_FOLDER} matches; only their newest are ` +
        'included. Narrow the filters or use mail_search_messages on those folders.',
    );
  }
  return parts.join(' ');
}
