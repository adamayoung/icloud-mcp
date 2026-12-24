import type { CallToolResult } from '@modelcontextprotocol/server';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { CalDavClient, CalDavError, ICLOUD_CALDAV_URL, type FetchFn } from '../calendar/caldav.js';
import { holdsEvents } from '../calendar/index.js';
import { CardDavClient, CardDavError, ICLOUD_CARDDAV_URL } from '../contacts/carddav.js';
import { isValidTimeZone } from '../calendar/time.js';
import { toToolError as mailToolError } from '../mail/index.js';
import { NotFoundError } from '../mail/operations.js';
import { connectToICloud, withImapSession, type ImapConnector } from '../mail/session.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import { calendarChanges, mailChanges } from './changes.js';
import {
  decodeCursor,
  encodeCursor,
  InvalidCursorError,
  MAX_CURSOR_LENGTH,
  type ChangeCursor,
} from './cursor.js';
import { diagnoseCalDav, diagnoseCardDav, diagnoseMail, rejectedCredentials } from './diagnose.js';

/**
 * Account-wide tools that span mail and calendar: a "what changed since" feed, who the
 * credentials belong to, and connection diagnostics. Read-only like everything else: IMAP folders
 * are only STATUSed or EXAMINEd, and DAV requests are PROPFIND and REPORT.
 */

const READ_ONLY = { readOnlyHint: true, destructiveHint: false, openWorldHint: true } as const;
const MAX_FOLDERS = 5;

export interface AccountToolsOptions {
  connect?: ImapConnector;
  fetch?: FetchFn;
  /** Defaults to `https://caldav.icloud.com/`. */
  calDavUrl?: string;
  /** Defaults to `https://contacts.icloud.com/`. */
  cardDavUrl?: string;
}

/** Map a failure from either upstream to a tool error, reporting rejected credentials once. */
function toToolError(context: ToolContext, tool: string, error: unknown): CallToolResult {
  if (error instanceof InvalidCursorError) return errorResult(error.message);
  if (error instanceof CalDavError || error instanceof CardDavError) {
    if (error.isAuthFailure) context.reportAuthFailure();
    context.logger.warn('account tool failed', { tool, status: error.status, error });
    return errorResult(error.message);
  }
  if (looksLikeImapError(error)) return mailToolError(context, tool, error);
  // Neither IMAP nor DAV said anything: don't blame iCloud Mail for, say, a calendar parse error.
  context.logger.error('account tool failed', { tool, error });
  return errorResult('Could not reach iCloud. Try again in a moment.');
}

/** imapflow errors carry one of these; bare TypeErrors and the like from our own code don't. */
function looksLikeImapError(error: unknown): boolean {
  if (error instanceof NotFoundError) return true;
  if (typeof error !== 'object' || error === null) return false;
  return ['authenticationFailed', 'responseText', 'serverResponseCode', 'code'].some(
    (key) => key in error,
  );
}

async function run(
  context: ToolContext,
  tool: string,
  body: () => Promise<CallToolResult>,
): Promise<CallToolResult> {
  try {
    return await body();
  } catch (error) {
    return toToolError(context, tool, error);
  }
}

export function createAccountTools(options: AccountToolsOptions = {}): ToolModule {
  const connect = options.connect ?? connectToICloud;
  const calDavUrl = options.calDavUrl ?? ICLOUD_CALDAV_URL;
  const cardDavUrl = options.cardDavUrl ?? ICLOUD_CARDDAV_URL;

  return {
    name: 'account',
    register(server, context) {
      const dav = (baseUrl: string) =>
        new CalDavClient(context.credentials, { fetch: options.fetch, baseUrl });

      server.registerTool(
        'account_list_changes',
        {
          title: 'What changed since',
          description:
            'Report new mail and calendar changes since an earlier call. Call it first without ' +
            '`cursor`: that sets a baseline and returns a cursor. Pass that cursor next time to ' +
            'get mail that arrived in the watched folders (sender, subject, date, mailing-list ' +
            'flag; never bodies) and, per calendar, events added, changed or removed. Every call ' +
            'returns a fresh cursor to use next. A folder or calendar in state "reset" could not ' +
            'be compared (iCloud rebuilt its ids) and starts again from now. Never marks mail read.',
          inputSchema: z.object({
            cursor: z
              .string()
              .min(1)
              .max(MAX_CURSOR_LENGTH)
              .optional()
              .describe('The `cursor` from the previous call. Omit to start a new baseline.'),
            folders: z
              .array(z.string().min(1).max(512))
              .min(1)
              .max(MAX_FOLDERS)
              .default(['INBOX'])
              .describe(
                `Mail folders to watch, as paths from mail_list_folders (up to ${MAX_FOLDERS}). ` +
                  'The cursor tracks exactly these; a folder not in the cursor starts a baseline.',
              ),
            mail: z.boolean().default(true).describe('Include new mail.'),
            calendar: z.boolean().default(true).describe('Include calendar changes.'),
            limit: z
              .number()
              .int()
              .min(1)
              .max(100)
              .default(20)
              .describe('Most messages per folder and events per calendar to list in full.'),
            timeZone: z
              .string()
              .refine(isValidTimeZone, 'Must be an IANA time zone such as Europe/London')
              .optional()
              .describe('IANA time zone to show event times in. Defaults to each event’s own.'),
          }),
          annotations: READ_ONLY,
        },
        (args) =>
          run(context, 'account_list_changes', async () => {
            const cursor = args.cursor === undefined ? undefined : decodeCursor(args.cursor);
            const folders = [...new Set(args.folders)];

            const [mail, calendar] = await Promise.allSettled([
              args.mail
                ? withImapSession(connect, context.credentials, (s) =>
                    mailChanges(s, folders, cursor, args.limit),
                  )
                : Promise.resolve(undefined),
              args.calendar
                ? (async () => {
                    const client = dav(calDavUrl);
                    const calendars = (await client.listCalendars()).filter(holdsEvents);
                    return calendarChanges(client, calendars, cursor, {
                      limit: args.limit,
                      timeZone: args.timeZone,
                    });
                  })()
                : Promise.resolve(undefined),
            ]);
            // One error result (and at most one auth-failure report) even if both failed.
            if (mail.status === 'rejected') throw mail.reason;
            if (calendar.status === 'rejected') throw calendar.reason;

            // A section that was switched off keeps its old state, so it can be switched back on.
            const next: ChangeCursor = { t: Date.now() };
            const mailState = mail.value?.next ?? cursor?.mail;
            const calState = calendar.value?.next ?? cursor?.cal;
            if (mailState) next.mail = mailState;
            if (calState) next.cal = calState;

            return jsonResult({
              since: cursor === undefined ? null : new Date(cursor.t).toISOString(),
              baseline: cursor === undefined,
              cursor: encodeCursor(next),
              ...(mail.value && {
                mail: {
                  newCount: mail.value.folders.reduce((n, f) => n + f.newCount, 0),
                  folders: mail.value.folders,
                },
              }),
              ...(calendar.value && {
                calendar: {
                  changedCount: calendar.value.calendars.reduce((n, c) => n + c.changedCount, 0),
                  removedCount: calendar.value.calendars.reduce((n, c) => n + c.removedCount, 0),
                  calendars: calendar.value.calendars,
                  removedCalendars: calendar.value.removedCalendars,
                },
              }),
            });
          }),
      );

      server.registerTool(
        'account_get_identity',
        {
          title: 'Who am I',
          description:
            'Show who the credentials belong to, as iCloud describes the account: its display ' +
            'name and email addresses (preferred first). Useful to check which account a ' +
            'connection is using.',
          annotations: READ_ONLY,
        },
        () =>
          run(context, 'account_get_identity', async () => {
            const info = await dav(calDavUrl).principalInfo();
            return jsonResult({
              displayName: info.displayName,
              email: info.emails[0] ?? null,
              emails: info.emails,
            });
          }),
      );

      server.registerTool(
        'account_diagnose_mail',
        {
          title: 'Check the mail connection',
          description:
            'Check iCloud Mail (IMAP) step by step: TLS connect and login, folder listing and ' +
            'INBOX status, with timings, plus the server’s capabilities. Each failed step says ' +
            'why (rejected credentials, DNS, timeout...). Changes nothing.',
          annotations: READ_ONLY,
        },
        () =>
          run(context, 'account_diagnose_mail', async () => {
            const diagnosis = await diagnoseMail(connect, context.credentials);
            if (rejectedCredentials(diagnosis.steps)) context.reportAuthFailure();
            return jsonResult({ ...diagnosis });
          }),
      );

      server.registerTool(
        'account_diagnose_dav',
        {
          title: 'Check the calendar and contacts connections',
          description:
            'Check iCloud CalDAV (calendars) and CardDAV (contacts) discovery step by step: ' +
            'principal, home collection and the shard host it lives on, and a calendar listing, ' +
            'with timings. Each failed step says why. Changes nothing.',
          annotations: READ_ONLY,
        },
        () =>
          run(context, 'account_diagnose_dav', async () => {
            const [caldav, carddav] = await Promise.all([
              diagnoseCalDav(dav(calDavUrl), calDavUrl),
              diagnoseCardDav(
                new CardDavClient(context.credentials, {
                  fetch: options.fetch,
                  baseUrl: cardDavUrl,
                }),
                cardDavUrl,
              ),
            ]);
            if (rejectedCredentials([...caldav.steps, ...carddav.steps])) {
              context.reportAuthFailure();
            }
            return jsonResult({ ok: caldav.ok && carddav.ok, services: [caldav, carddav] });
          }),
      );
    },
  };
}

export const accountTools: ToolModule = createAccountTools();
