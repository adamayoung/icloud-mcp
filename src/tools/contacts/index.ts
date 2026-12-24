import { randomUUID } from 'node:crypto';
import type { CallToolResult } from '@modelcontextprotocol/server';
import { z } from 'zod';
import type { ToolContext } from '../../mcp/context.js';
import { errorResult, jsonResult } from '../result.js';
import type { ToolModule } from '../types.js';
import {
  confirmToken,
  confirmWrite,
  DESTRUCTIVE_WRITE,
  WRITE,
  writeErrorResult,
} from '../write.js';
import { CardDavClient, CardDavError, type FetchFn } from './carddav.js';
import { matches, parseVCard, summarize, type Contact } from './vcard.js';
import {
  applyFields,
  ContactInputError,
  diffContacts,
  editable,
  createCard,
  parseContact,
  stampCard,
  type ContactFields,
} from './vcardWrite.js';

/**
 * iCloud Contacts tools (CardDAV, contacts.icloud.com). Reads send only PROPFIND and REPORT.
 * Create and update go through `confirmWrite` and end in one conditional PUT of a single vCard.
 * Every call authenticates with `context.credentials`.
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
    const refused = writeErrorResult(error);
    if (refused) return refused;
    if (error instanceof ContactInputError) return errorResult(error.message);
    if (error instanceof CardDavError) {
      if (error.isAuthFailure) context.reportAuthFailure();
      context.logger.warn('contacts tool failed', { tool, status: error.status, error });
      return errorResult(error.message);
    }
    context.logger.error('contacts tool crashed', { tool, error });
    return errorResult('Contacts request failed unexpectedly');
  }
}

/** No control characters (a value can't smuggle in vCard lines), plus a length cap. */
const NO_CONTROL = /^\P{Cc}*$/u;
const NOTE_CONTROL = /^(?:\P{Cc}|[\t\n\r])*$/u;

const text = (max: number, what: string) =>
  z
    .string()
    .trim()
    .max(max)
    .regex(NO_CONTROL, 'Must not contain control characters')
    .describe(what);

/** Parts of N, ORG and ADR: semicolons separate the parts and Apple's readers don't unescape them. */
const part = (max: number, what: string) =>
  text(max, what).refine((v) => !v.includes(';'), 'Must not contain ";"');

const label = z
  .string()
  .trim()
  .min(1)
  .max(50)
  .regex(/^[^\p{Cc},;\\]*$/u, 'Must not contain control characters , ; or \\')
  .describe(
    'home, work, mobile (phones), iphone, main, pager, fax, home fax, work fax, other fax, ' +
      'homepage (URLs), other, or any custom label. Leave out for none.',
  );
const primary = z.boolean().optional().describe('Mark as the preferred entry of its kind.');

const entries = (value: z.ZodType<string>, what: string, max = 20) =>
  z
    .array(z.object({ label: label.optional(), value, primary }))
    .max(max)
    .describe(`${what} Replaces the whole list; [] removes them all.`);

const birthday = z
  .string()
  .regex(/^(\d{4}-\d{2}-\d{2}|--\d{2}-\d{2})$/, 'Use YYYY-MM-DD, or --MM-DD without a year')
  .refine((v) => {
    const [year, month, day] = v.startsWith('--')
      ? [2000, Number(v.slice(2, 4)), Number(v.slice(5, 7))]
      : [Number(v.slice(0, 4)), Number(v.slice(5, 7)), Number(v.slice(8, 10))];
    const date = new Date(Date.UTC(year, month - 1, day));
    return date.getUTCMonth() === month - 1 && date.getUTCDate() === day;
  }, 'Not a real date')
  .describe('Birthday as YYYY-MM-DD, or --MM-DD when the year is unknown.');

/**
 * The editable fields. For updates every field is optional and nullable: left out keeps the
 * current value, null clears it.
 */
function fieldShape(nullable: boolean) {
  const opt = <T extends z.ZodType>(schema: T) =>
    (nullable ? schema.nullable() : schema).optional();
  return {
    prefix: opt(part(50, 'Name prefix, e.g. "Dr".')),
    given: opt(part(100, 'First name.')),
    middle: opt(part(100, 'Middle name.')),
    family: opt(part(100, 'Last name.')),
    suffix: opt(part(50, 'Name suffix, e.g. "Jr".')),
    nickname: opt(text(100, 'Nickname.')),
    organization: opt(part(200, 'Company or organization.')),
    department: opt(
      part(200, 'Department. Units below it (subDepartments) are kept unless both are cleared.'),
    ),
    jobTitle: opt(text(200, 'Job title.')),
    emails: entries(z.email().max(254).describe('Email address.'), 'Email addresses.').optional(),
    phones: entries(
      z
        .string()
        .trim()
        .min(1)
        .max(50)
        .regex(/^[0-9A-Za-z +().#*/-]+$/, 'Digits, spaces and + ( ) . # * / - only')
        .describe('Phone number, e.g. "+44 7700 900123".'),
      'Phone numbers.',
    ).optional(),
    addresses: z
      .array(
        z.object({
          label: label.optional(),
          primary,
          poBox: part(100, 'PO box.').optional(),
          extended: part(200, 'Extended address (flat, building).').optional(),
          street: z
            .string()
            .trim()
            .max(300)
            .regex(NOTE_CONTROL, 'Must not contain control characters other than newlines')
            .refine((v) => !v.includes(';'), 'Must not contain ";"')
            .describe('Street; may span lines.')
            .optional(),
          city: part(100, 'City.').optional(),
          region: part(100, 'County, state or region.').optional(),
          postalCode: part(30, 'Postcode or ZIP.').optional(),
          country: part(100, 'Country.').optional(),
        }),
      )
      .max(10)
      .describe('Postal addresses. Replaces the whole list; [] removes them all.')
      .optional(),
    urls: entries(
      z
        .url({ protocol: /^https?$/ })
        .max(2000)
        .refine((v) => !/[,;\\\s]/.test(v), 'Must not contain , ; \\ or spaces')
        .describe('Web address (http or https).'),
      'Web addresses.',
    ).optional(),
    birthday: opt(birthday),
    note: opt(
      z
        .string()
        .max(10_000)
        .regex(NOTE_CONTROL, 'Must not contain control characters other than newlines and tabs')
        .describe('Note (may span lines).'),
    ),
  };
}

/** The tool's arguments minus the id, token and anything left out. */
function fieldsOf(args: Record<string, unknown>): ContactFields {
  const fields: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(args)) {
    if (key !== 'contactId' && key !== 'confirmToken' && value !== undefined) fields[key] = value;
  }
  return fields;
}

const digitsOf = (s: string) => s.replace(/\D/g, '');

/** Existing contacts a new one might duplicate: same name, email or phone number. */
function duplicatesOf(contact: Contact, existing: Contact[]) {
  const emails = new Set(contact.emails.map((e) => e.value.toLowerCase()));
  const phones = new Set(contact.phones.map((p) => digitsOf(p.value)).filter((d) => d.length >= 7));
  const name = contact.name.toLowerCase();
  return existing
    .filter(
      (other) =>
        other.name.toLowerCase() === name ||
        other.emails.some((e) => emails.has(e.value.toLowerCase())) ||
        other.phones.some((p) => phones.has(digitsOf(p.value))),
    )
    .sort((a, b) => a.id.localeCompare(b.id))
    .slice(0, 10)
    .map((other) => ({ id: other.id, name: other.name }));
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
          inputSchema: z.object({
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
          }),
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
          inputSchema: z.object({
            contactId: z
              .string()
              .min(3)
              .max(600)
              .describe('The contact id from contacts_search_contacts.'),
          }),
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

      server.registerTool(
        'contacts_create_contact',
        {
          title: 'Create contact',
          description:
            'Add a new contact to iCloud Contacts. Needs at least a name or an organization. ' +
            'Without confirmToken it changes nothing and returns a preview (the contact as it ' +
            'will be saved, plus any existing contacts with the same name, email or phone, so ' +
            'you can offer contacts_update_contact instead) and a confirmToken. Call again with ' +
            'the same arguments and the token, once the user agrees, to save it.',
          inputSchema: z.object({ ...fieldShape(false), confirmToken }),
          annotations: { title: 'Create contact', ...WRITE },
        },
        ({ confirmToken: token, ...args }) =>
          run(context, 'contacts_create_contact', async () => {
            const carddav = client();
            const fields = fieldsOf(args);
            const vcard = createCard(fields);
            return jsonResult(
              await confirmWrite(context, {
                tool: 'contacts_create_contact',
                args,
                confirmToken: token,
                preview: async () => {
                  const books = await carddav.listAddressBooks();
                  const book = books[0];
                  if (!book) throw new CardDavError('iCloud did not return an address book');
                  const existing: Contact[] = [];
                  for (const each of books) {
                    const bookId = lastSegment(each.url);
                    for (const card of await carddav.listCards(each.url)) {
                      const parsed = parseVCard(card.data, `${bookId}/${lastSegment(card.url)}`);
                      if (parsed && !parsed.isGroup) existing.push(parsed.contact);
                    }
                  }
                  const contact = parseContact(vcard);
                  return {
                    action: 'create contact',
                    addressBookId: lastSegment(book.url),
                    contact: editable(contact),
                    possibleDuplicates: duplicatesOf(contact, existing),
                  };
                },
                commit: async (preview) => {
                  const home = await carddav.addressBookHome();
                  const uid = randomUUID().toUpperCase();
                  const contactId = `${preview.addressBookId}/${uid}.vcf`;
                  const data = stampCard(vcard, new Date(), uid);
                  await carddav.putCard(contactUrl(home, contactId), data, { create: true });
                  const saved = parseVCard(data, contactId);
                  return { contactId, contact: saved?.contact };
                },
                audit: (preview, result) => ({
                  name: preview.contact.name,
                  addressBookId: preview.addressBookId,
                  contactId: typeof result?.contactId === 'string' ? result.contactId : undefined,
                }),
              }),
            );
          }),
      );

      server.registerTool(
        'contacts_update_contact',
        {
          title: 'Update contact',
          description:
            'Change fields of an existing iCloud contact. Fields left out stay as they are, null ' +
            'clears one, and emails, phones, addresses and urls each replace the whole list ' +
            '(get the contact first to keep entries). Everything else on the card (photo, other ' +
            'dates, related names, social profiles) is kept. Without confirmToken it changes ' +
            'nothing and returns a preview of each changed field (from, to) and a confirmToken. ' +
            'Call again with the same arguments and the token, once the user agrees, to save. ' +
            'Contact groups cannot be changed.',
          inputSchema: z.object({
            contactId: z
              .string()
              .min(3)
              .max(600)
              .describe('The contact id from contacts_search_contacts.'),
            ...fieldShape(true),
            confirmToken,
          }),
          annotations: { title: 'Update contact', ...DESTRUCTIVE_WRITE },
        },
        ({ confirmToken: token, ...args }) =>
          run(context, 'contacts_update_contact', async () => {
            const carddav = client();
            const fields = fieldsOf(args);
            if (Object.keys(fields).length === 0) {
              return errorResult('Nothing to change: pass at least one field to update.');
            }
            let target: { url: string; etag: string; vcard: string } | undefined;
            return jsonResult(
              await confirmWrite(context, {
                tool: 'contacts_update_contact',
                args,
                confirmToken: token,
                preview: async () => {
                  const home = await carddav.addressBookHome();
                  const url = contactUrl(home, args.contactId);
                  const card = await carddav.getCard(url);
                  const parsed = card ? parseVCard(card.data, args.contactId) : null;
                  if (!card || !parsed || parsed.isGroup) {
                    throw new ContactInputError(
                      `No contact with id ${args.contactId}. Use contacts_search_contacts to ` +
                        'find ids.',
                    );
                  }
                  if (card.etag === null) {
                    throw new CardDavError(
                      'iCloud did not say which version of the contact this is, so it was not ' +
                        'changed',
                    );
                  }
                  const vcard = applyFields(card.data, fields);
                  const changes = diffContacts(parsed.contact, parseContact(vcard));
                  if (Object.keys(changes).length === 0) {
                    throw new ContactInputError(
                      'Nothing to change: the contact already has those values.',
                    );
                  }
                  target = { url, etag: card.etag, vcard };
                  return {
                    action: 'update contact',
                    contactId: args.contactId,
                    name: parsed.contact.name,
                    changes,
                    // Binds the token to this version of the card: an edit since then means a
                    // new preview, and the PUT's If-Match refuses anything that slips in later.
                    version: card.etag,
                  };
                },
                commit: async () => {
                  if (!target) throw new Error('commit without preview');
                  const data = stampCard(target.vcard, new Date());
                  await carddav.putCard(target.url, data, { etag: target.etag });
                  const saved = parseVCard(data, args.contactId);
                  return { contactId: args.contactId, contact: saved?.contact };
                },
                // Which fields changed, never their values.
                audit: (preview) => ({
                  contactId: preview.contactId,
                  name: preview.name,
                  fields: Object.keys(preview.changes).join(','),
                }),
              }),
            );
          }),
      );
    },
  };
}

export const contactsTools: ToolModule = createContactsTools();
