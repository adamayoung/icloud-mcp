import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import { CardDavClient, CardDavError, type FetchFn } from './carddav.js';
import { matches, parseVCard, summarize, type Contact } from './vcard.js';

/**
 * iCloud Contacts tools (CardDAV, contacts.icloud.com). Read-only: the client only sends PROPFIND
 * and REPORT, and authenticates every call with `context.credentials`.
 */

const DEFAULT_LIMIT = 25;
const MAX_LIMIT = 100;

const READ_ONLY = { readOnlyHint: true, destructiveHint: false, openWorldHint: true } as const;

export interface ContactsToolsOptions {
  /** Injected for tests; defaults to global `fetch`. */
  fetch?: FetchFn;
  /** Defaults to `https://contacts.icloud.com/`. */
  baseUrl?: string;
}

const SEGMENT = /^[^/\\]{1,255}$/;
const isSafeSegment = (s: string) => SEGMENT.test(s) && s !== '.' && s !== '..';

const lastSegment = (url: string) =>
  decodeURIComponent(new URL(url).pathname.split('/').filter(Boolean).at(-1) ?? '');

/** `addressBookId/resource.vcf` -> absolute URL inside the caller's own address book home. */
function contactUrl(home: string, contactId: string): string {
  const slash = contactId.indexOf('/');
  const book = contactId.slice(0, slash);
  const resource = contactId.slice(slash + 1);
  if (slash <= 0 || !isSafeSegment(book) || !isSafeSegment(resource)) {
    throw new CardDavError(`Invalid contact id: ${contactId}`);
  }
  return new URL(`${encodeURIComponent(book)}/${encodeURIComponent(resource)}`, home).href;
}

async function run(context: ToolContext, tool: string, body: () => Promise<CallToolResult>) {
  try {
    return await body();
  } catch (error) {
    if (error instanceof CardDavError) {
      if (error.isAuthFailure) context.reportAuthFailure();
      context.logger.warn('contacts tool failed', { tool, status: error.status, error });
      return errorResult(error.message);
    }
    context.logger.error('contacts tool crashed', { tool, error });
    return errorResult('Contacts request failed unexpectedly');
  }
}

export function createContactsTools(options: ContactsToolsOptions = {}): ToolModule {
  return {
    name: 'contacts',
    register(server, context) {
      const client = () =>
        new CardDavClient(context.credentials, { fetch: options.fetch, baseUrl: options.baseUrl });

      server.registerTool(
        'contacts_search_contacts',
        {
          title: 'Search contacts',
          description:
            'Find iCloud contacts whose name, nickname, organization, job title, email or phone ' +
            'number contains every word of the query (case-insensitive; phone numbers also match ' +
            'on digits alone). Returns names, emails and phones, sorted by name, with the id to ' +
            'pass to contacts_get_contact. Groups are left out. Changes nothing.',
          inputSchema: {
            query: z
              .string()
              .trim()
              .min(1)
              .max(200)
              .describe('Words to look for, e.g. "jane acme" or "07700 900123".'),
            limit: z
              .number()
              .int()
              .min(1)
              .max(MAX_LIMIT)
              .default(DEFAULT_LIMIT)
              .describe(`Maximum contacts to return (default ${DEFAULT_LIMIT}).`),
          },
          annotations: { title: 'Search contacts', ...READ_ONLY },
        },
        (args) =>
          run(context, 'contacts_search_contacts', async () => {
            const carddav = client();
            const found: Contact[] = [];
            for (const book of await carddav.listAddressBooks()) {
              const bookId = lastSegment(book.url);
              for (const card of await carddav.listCards(book.url)) {
                const parsed = parseVCard(card.data, `${bookId}/${lastSegment(card.url)}`);
                if (parsed && !parsed.isGroup && matches(parsed.contact, args.query)) {
                  found.push(parsed.contact);
                }
              }
            }
            found.sort((a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id));
            return jsonResult({
              count: Math.min(found.length, args.limit),
              truncated: found.length > args.limit,
              contacts: found.slice(0, args.limit).map(summarize),
            });
          }),
      );

      server.registerTool(
        'contacts_get_contact',
        {
          title: 'Get contact',
          description:
            'Get one iCloud contact in full: names, organization, emails, phones, postal ' +
            'addresses, URLs, birthday and other dates, related names and note. Photos are not ' +
            'returned. Changes nothing.',
          inputSchema: {
            contactId: z
              .string()
              .min(3)
              .max(600)
              .describe('The contact id from contacts_search_contacts.'),
          },
          annotations: { title: 'Get contact', ...READ_ONLY },
        },
        (args) =>
          run(context, 'contacts_get_contact', async () => {
            const carddav = client();
            const home = await carddav.addressBookHome();
            const card = await carddav.getCard(contactUrl(home, args.contactId));
            const parsed = card ? parseVCard(card.data, args.contactId) : null;
            if (!parsed || parsed.isGroup) {
              return errorResult(
                `No contact with id ${args.contactId}. Use contacts_search_contacts to find ids.`,
              );
            }
            return jsonResult({ contact: parsed.contact });
          }),
      );
    },
  };
}

export const contactsTools: ToolModule = createContactsTools();
