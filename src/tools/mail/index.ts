import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import {
  listAttachments,
  listFolders,
  NotFoundError,
  readMessage,
  searchMessages,
} from './operations.js';
import { searchAllFolders } from './searchAll.js';
import {
  connectToICloud,
  withImapSession,
  type ImapConnector,
  type ImapSession,
} from './session.js';

const READ_ONLY = { readOnlyHint: true, destructiveHint: false, openWorldHint: true } as const;

const folder = z
  .string()
  .min(1)
  .max(512)
  .describe(
    'Folder path exactly as returned by mail_list_folders, e.g. "INBOX" or "Sent Messages".',
  );
const uid = z
  .number()
  .int()
  .positive()
  .describe('Message UID within the folder, as returned by mail_search_messages.');
const day = z.iso.date();

/** Filters shared by the single-folder and all-folder searches. */
const filters = {
  since: day.optional().describe('Received on or after this day (YYYY-MM-DD).'),
  before: day.optional().describe('Received before this day (YYYY-MM-DD).'),
  from: z.string().min(1).max(256).optional().describe('Match in the From header.'),
  to: z.string().min(1).max(256).optional().describe('Match in the To header.'),
  subject: z.string().min(1).max(256).optional().describe('Match in the subject.'),
  text: z.string().min(1).max(256).optional().describe('Match anywhere in the headers or body.'),
  unreadOnly: z.boolean().optional().describe('Only messages not yet read.'),
  flaggedOnly: z.boolean().optional().describe('Only flagged messages.'),
};

/**
 * iCloud Mail tools (IMAP, imap.mail.me.com:993). Read-only: every mailbox is opened with EXAMINE
 * and bodies are fetched with BODY.PEEK, so nothing is marked as read or otherwise changed. A new
 * connection is opened with the caller's credentials for each tool call and closed before it
 * returns.
 */
export function createMailTools(connect: ImapConnector = connectToICloud): ToolModule {
  return {
    name: 'mail',
    register(server, context) {
      const run = (
        tool: string,
        work: (session: ImapSession) => Promise<Record<string, unknown>>,
      ) => runTool(context, connect, tool, work);

      server.registerTool(
        'mail_list_folders',
        {
          title: 'List mail folders',
          description:
            'List every iCloud Mail folder with its path, special use (Inbox, Sent, Drafts, Trash, ' +
            'Junk, Archive), and total and unread message counts.',
          annotations: READ_ONLY,
        },
        () => run('mail_list_folders', async (s) => ({ folders: await listFolders(s) })),
      );

      server.registerTool(
        'mail_search_messages',
        {
          title: 'Search or list messages',
          description:
            'List messages in one folder, newest first, optionally filtered. With no filters it ' +
            'lists the folder. Dates are whole days (YYYY-MM-DD) compared against the received ' +
            'date: `since` is inclusive, `before` is exclusive. Text filters are case-insensitive ' +
            'substring matches done by iCloud. Page with `offset` and the returned `nextOffset`.',
          inputSchema: {
            folder: folder.default('INBOX'),
            ...filters,
            limit: z.number().int().min(1).max(100).default(25),
            offset: z.number().int().min(0).default(0),
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run('mail_search_messages', async (s) => ({ ...(await searchMessages(s, args)) })),
      );

      server.registerTool(
        'mail_search_all_folders',
        {
          title: 'Search all mail folders',
          description:
            'Search every mail folder at once and merge the matches newest first (by received ' +
            'date), each with its `folder` and `uid` for mail_read_message. Same filters as ' +
            'mail_search_messages. Trash and Junk are skipped unless `includeTrashAndJunk` is ' +
            'set or they are named in `folders`. Folders are searched a few at a time, Inbox, ' +
            'Sent and Archive first, then largest first. It stops starting new folders after ' +
            '`timeBudgetSeconds` and returns what it found with `complete: false`, a count of ' +
            'the folders it did not reach grouped by top-level folder in `foldersNotSearched`, ' +
            'and a `note`. Page with `offset` and `nextOffset`.',
          inputSchema: {
            ...filters,
            folders: z
              .array(folder)
              .max(200)
              .optional()
              .describe(
                'Only search these folders and any folders inside them (paths from ' +
                  'mail_list_folders).',
              ),
            excludeFolders: z
              .array(folder)
              .max(200)
              .optional()
              .describe('Skip these folders and any folders inside them.'),
            includeTrashAndJunk: z.boolean().default(false).describe('Also search Trash and Junk.'),
            timeBudgetSeconds: z
              .number()
              .int()
              .min(5)
              .max(120)
              .default(25)
              .describe('Stop searching new folders after this many seconds.'),
            limit: z.number().int().min(1).max(50).default(25).describe('Messages per page.'),
            offset: z.number().int().min(0).max(1000).default(0).describe('Messages to skip.'),
          },
          annotations: READ_ONLY,
        },
        ({ timeBudgetSeconds, ...args }) =>
          run('mail_search_all_folders', async (s) => ({
            ...(await searchAllFolders(
              s,
              { ...args, timeBudgetMs: timeBudgetSeconds * 1000 },
              // Extra connections for searching folders in parallel, with the same credentials.
              { openSession: () => connect(context.credentials) },
            )),
          })),
      );

      server.registerTool(
        'mail_list_unread',
        {
          title: 'List unread messages',
          description:
            'List the unread messages in one folder (the inbox by default), newest first, with ' +
            '`total` unread. Optionally only those received on or after `since` (YYYY-MM-DD). ' +
            'Page with `offset` and the returned `nextOffset`. Listing does not mark anything ' +
            'as read; use mail_read_message to read one.',
          inputSchema: {
            folder: folder.default('INBOX'),
            since: day.optional().describe('Received on or after this day (YYYY-MM-DD).'),
            limit: z.number().int().min(1).max(100).default(25).describe('Messages per page.'),
            offset: z.number().int().min(0).default(0).describe('Messages to skip.'),
          },
          annotations: READ_ONLY,
        },
        (args) =>
          run('mail_list_unread', async (s) => ({
            ...(await searchMessages(s, { ...args, unreadOnly: true })),
          })),
      );

      server.registerTool(
        'mail_read_message',
        {
          title: 'Read a message',
          description:
            'Read one message: headers, the body as plain text (HTML-only mail is converted to ' +
            'text), and attachment metadata. Does not mark the message as read.',
          inputSchema: {
            folder,
            uid,
            maxBodyChars: z
              .number()
              .int()
              .min(100)
              .max(200_000)
              .default(20_000)
              .describe('Truncate the body after this many characters.'),
          },
          annotations: READ_ONLY,
        },
        ({ folder: path, uid: id, maxBodyChars }) =>
          run('mail_read_message', async (s) => ({
            ...(await readMessage(s, path, id, maxBodyChars)),
          })),
      );

      server.registerTool(
        'mail_get_attachments',
        {
          title: 'List message attachments',
          description:
            'List the attachments of one message (filename, MIME type, size, part number). ' +
            'Metadata only: attachment contents are never downloaded.',
          inputSchema: { folder, uid },
          annotations: READ_ONLY,
        },
        ({ folder: path, uid: id }) =>
          run('mail_get_attachments', async (s) => ({
            folder: path,
            uid: id,
            attachments: await listAttachments(s, path, id),
          })),
      );
    },
  };
}

export const mailTools: ToolModule = createMailTools();

async function runTool(
  context: ToolContext,
  connect: ImapConnector,
  tool: string,
  work: (session: ImapSession) => Promise<Record<string, unknown>>,
): Promise<CallToolResult> {
  try {
    return jsonResult(await withImapSession(connect, context.credentials, work));
  } catch (error) {
    return toToolError(context, tool, error);
  }
}

interface ImapErrorShape {
  authenticationFailed?: boolean;
  serverResponseCode?: string;
  responseText?: string;
  code?: string;
}

/** Map an IMAP failure to a tool error: auth -> rate limiter, missing folder, or generic. */
export function toToolError(context: ToolContext, tool: string, error: unknown): CallToolResult {
  if (error instanceof NotFoundError) return errorResult(error.message);

  const imap = (typeof error === 'object' && error !== null ? error : {}) as ImapErrorShape;
  if (imap.authenticationFailed === true) {
    context.reportAuthFailure();
    context.logger.warn('iCloud rejected IMAP credentials', { tool });
    return errorResult(
      'iCloud rejected the Apple ID or app-specific password. Check both and try again.',
    );
  }
  const response = `${imap.serverResponseCode ?? ''} ${imap.responseText ?? ''}`.toLowerCase();
  if (
    response.includes('nonexistent') ||
    /doesn.?t exist|does not exist|not found/.test(response)
  ) {
    return errorResult('That folder does not exist. Use mail_list_folders to see valid paths.');
  }

  context.logger.error('IMAP tool failed', { tool, error, code: imap.code });
  return errorResult('Could not reach iCloud Mail. Try again in a moment.');
}
