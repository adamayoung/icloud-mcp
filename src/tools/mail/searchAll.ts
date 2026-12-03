import {
  listFolders,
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
  /** In scope but not reached before the time budget ran out. */
  foldersNotSearched: string[];
  /** Folders whose search failed. */
  failedFolders: string[];
  /** Paths given in `folders` that don't exist or can't hold messages. */
  unknownFolders: string[];
  /** Folders with more matches than were merged; only their newest matches are included. */
  cappedFolders: { folder: string; matches: number }[];
  note?: string;
}

interface Hit {
  folder: string;
  uid: number;
  received: number;
}

/**
 * Search every folder in scope on one connection, one folder at a time (IMAP has no
 * cross-folder search on iCloud: no MULTISEARCH), then merge newest first by received date.
 *
 * Pass 1 opens each folder read-only, runs SEARCH and fetches only UID + INTERNALDATE for the
 * matches. Pass 2 fetches full summaries for just the requested page.
 */
export async function searchAllFolders(
  session: ImapSession,
  criteria: SearchAllCriteria,
  now: () => number = Date.now,
): Promise<SearchAllResult> {
  const started = now();
  const all = await listFolders(session);
  const { scope, unknownFolders } = selectFolders(all, criteria);

  const query = toSearchQuery({ ...criteria, folder: '' });
  const hits: Hit[] = [];
  const failedFolders: string[] = [];
  const cappedFolders: SearchAllResult['cappedFolders'] = [];
  const foldersNotSearched: string[] = [];
  let foldersSearched = 0;
  let totalMatches = 0;
  let foldersSkippedEmpty = 0;
  let consecutiveFailures = 0;

  for (const folder of scope) {
    if (couldNotMatch(folder, criteria)) {
      foldersSkippedEmpty += 1;
      continue;
    }
    if (now() - started >= criteria.timeBudgetMs) {
      foldersNotSearched.push(folder.path);
      continue;
    }
    try {
      const found = await withReadOnlyMailbox(session, folder.path, async () => {
        const uids = ((await session.search(query, { uid: true })) || [])
          .slice()
          .sort((a, b) => b - a);
        const kept = uids.slice(0, MAX_MATCHES_PER_FOLDER);
        if (kept.length === 0) return { matches: 0, dated: [] as Hit[] };
        const fetched = await session.fetchAll(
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
      consecutiveFailures = 0;
      foldersSearched += 1;
      totalMatches += found.matches;
      hits.push(...found.dated);
      if (found.matches > found.dated.length) {
        cappedFolders.push({ folder: folder.path, matches: found.matches });
      }
    } catch (error) {
      if (isAuthFailure(error)) throw error;
      failedFolders.push(folder.path);
      consecutiveFailures += 1;
      if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) throw error;
    }
  }

  hits.sort((a, b) => b.received - a.received || a.folder.localeCompare(b.folder) || b.uid - a.uid);
  const page = hits.slice(criteria.offset, criteria.offset + criteria.limit);
  const messages = await fetchSummaries(session, page);

  const end = criteria.offset + page.length;
  const complete =
    foldersNotSearched.length === 0 && failedFolders.length === 0 && cappedFolders.length === 0;

  return {
    total: totalMatches,
    offset: criteria.offset,
    limit: criteria.limit,
    nextOffset: end < hits.length ? end : null,
    messages,
    complete,
    foldersSearched,
    foldersSkippedEmpty,
    foldersNotSearched,
    failedFolders,
    unknownFolders,
    cappedFolders,
    ...(complete ? {} : { note: noteFor(foldersNotSearched, failedFolders, cappedFolders) }),
  };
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
    const byPath = new Map(selectable.map((f) => [f.path, f]));
    scope = [];
    for (const path of new Set(criteria.folders)) {
      const found = byPath.get(path);
      if (found === undefined) unknownFolders.push(path);
      else scope.push(found);
    }
  } else {
    scope = selectable.filter(
      (f) =>
        criteria.includeTrashAndJunk === true ||
        !NOISY_SPECIAL_USE.has((f.specialUse ?? '').toLowerCase()),
    );
  }

  const excluded = criteria.excludeFolders ?? [];
  scope = scope.filter(
    (f) => !excluded.some((x) => f.path === x || f.path.startsWith(`${x}${f.delimiter}`)),
  );

  const isInbox = (f: Folder) => f.path.toUpperCase() === 'INBOX';
  scope.sort((a, b) => Number(isInbox(b)) - Number(isInbox(a)) || a.path.localeCompare(b.path));
  return { scope, unknownFolders: unknownFolders.sort() };
}

/** LIST-STATUS counts that rule a folder out without opening it. */
function couldNotMatch(folder: Folder, criteria: Pick<SearchAllCriteria, 'unreadOnly'>): boolean {
  if (folder.messages === 0) return true;
  return criteria.unreadOnly === true && folder.unseen === 0;
}

/** Fetch summaries for one page of hits, grouped by folder, keeping the merged order. */
async function fetchSummaries(session: ImapSession, page: Hit[]): Promise<FolderMessage[]> {
  const byFolder = new Map<string, number[]>();
  for (const hit of page) {
    const uids = byFolder.get(hit.folder) ?? [];
    uids.push(hit.uid);
    byFolder.set(hit.folder, uids);
  }
  const summaries = new Map<string, MessageSummary>();
  for (const [folder, uids] of byFolder) {
    await withReadOnlyMailbox(session, folder, async () => {
      const fetched = await session.fetchAll(toSequenceSet(uids), SUMMARY_FETCH, { uid: true });
      for (const m of fetched) summaries.set(`${folder}\u0000${m.uid}`, toSummary(m));
    });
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
  notSearched: string[],
  failed: string[],
  capped: SearchAllResult['cappedFolders'],
): string {
  const parts: string[] = [];
  if (notSearched.length > 0) {
    parts.push(
      `Ran out of time with ${notSearched.length} folder(s) not searched (listed in ` +
        'foldersNotSearched). Search those with `folders`, or narrow the filters.',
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
