import { canonicalJson } from '../../write/confirm.js';
import {
  lineValue,
  parseVCard,
  unfold,
  type Contact,
  type LabelledValue,
  type PostalAddress,
} from './vcard.js';

/**
 * Writing vCards for contacts_create_contact and contacts_update_contact.
 *
 * Edits work on the card's own content lines rather than a re-serialized parse, so every property
 * this server doesn't manage (photos, social profiles, X- extensions, Apple's grouping) is kept
 * exactly as iCloud stored it. Only the properties a change touches are rewritten, and only when
 * the requested value differs from the current one.
 */

/** A labelled email, phone or URL as the caller sends it. */
export interface EntryInput {
  label?: string | null | undefined;
  value: string;
  primary?: boolean | undefined;
}

export interface AddressInput {
  label?: string | null | undefined;
  primary?: boolean | undefined;
  poBox?: string | null | undefined;
  extended?: string | null | undefined;
  street?: string | null | undefined;
  city?: string | null | undefined;
  region?: string | null | undefined;
  postalCode?: string | null | undefined;
  country?: string | null | undefined;
}

/**
 * The fields a caller can set. Left out (`undefined`) keeps the current value, `null` clears it,
 * and a list replaces the whole list (`[]` clears it).
 */
export interface ContactFields {
  prefix?: string | null | undefined;
  given?: string | null | undefined;
  middle?: string | null | undefined;
  family?: string | null | undefined;
  suffix?: string | null | undefined;
  nickname?: string | null | undefined;
  organization?: string | null | undefined;
  department?: string | null | undefined;
  jobTitle?: string | null | undefined;
  emails?: EntryInput[] | undefined;
  phones?: EntryInput[] | undefined;
  addresses?: AddressInput[] | undefined;
  urls?: EntryInput[] | undefined;
  /** `YYYY-MM-DD`, or `--MM-DD` without a year. */
  birthday?: string | null | undefined;
  note?: string | null | undefined;
}

/** The fields a write can change, in the order previews list them. */
export const EDITABLE_FIELDS = [
  'name',
  'structuredName',
  'nickname',
  'organization',
  'department',
  'subDepartments',
  'jobTitle',
  'emails',
  'phones',
  'addresses',
  'urls',
  'birthday',
  'note',
] as const satisfies readonly (keyof Contact)[];

export type EditableContact = Pick<Contact, (typeof EDITABLE_FIELDS)[number]>;

/** The caller asked for something a vCard can't hold, or a contact with no name at all. */
export class ContactInputError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'ContactInputError';
  }
}

interface Line {
  /** The unfolded content line, exactly as stored (or as generated). */
  raw: string;
  /** Apple's `itemN` grouping, lowercased, or null. */
  group: string | null;
  /** Upper-case property name. */
  name: string;
}

/** Lines tied to an item by its group: removed with it, kept with it. */
const AUX = new Set(['X-ABLABEL', 'X-ABADR']);
const LINE = /^(?:([A-Za-z0-9-]+)\.)?([A-Za-z0-9-]+)[;:]/;

function toLines(data: string): Line[] {
  return unfold(data)
    .split(/\r\n|\n|\r/)
    .filter((raw) => raw.trim() !== '')
    .map((raw) => {
      const match = LINE.exec(raw);
      return {
        raw,
        group: match?.[1]?.toLowerCase() ?? null,
        name: match?.[2]?.toUpperCase() ?? '',
      };
    });
}

/** Fold at 75 characters (RFC 6350 3.2), never inside a surrogate pair. */
function fold(raw: string): string {
  const chars = Array.from(raw);
  if (chars.length <= 75) return raw;
  const parts = [chars.slice(0, 75).join('')];
  for (let i = 75; i < chars.length; i += 74) parts.push(` ${chars.slice(i, i + 74).join('')}`);
  return parts.join('\r\n');
}

const serialize = (lines: Line[]) => lines.map((l) => fold(l.raw)).join('\r\n') + '\r\n';

/** Escape a TEXT value (RFC 6350 3.4). Newlines become `\n`, so a value can't add properties. */
export function escapeText(value: string): string {
  return value
    .replace(/\\/g, '\\\\')
    .replace(/\r\n|\r|\n/g, '\\n')
    .replace(/,/g, '\\,')
    .replace(/;/g, '\\;');
}

const structured = (parts: (string | null | undefined)[]) =>
  parts.map((p) => escapeText(p ?? '')).join(';');

function line(name: string, params: string[], value: string, group: string | null = null): Line {
  const prefix = group === null ? '' : `${group}.`;
  const paramText = params.map((p) => `;${p}`).join('');
  return { raw: `${prefix}${name}${paramText}:${value}`, group, name: name.toUpperCase() };
}

/** Labels that are vCard TYPE values for each kind of entry; anything else is an `X-ABLabel`. */
const TYPE_LABELS: Record<ListKind, Record<string, string[]>> = {
  EMAIL: { home: ['HOME'], work: ['WORK'] },
  TEL: {
    mobile: ['CELL'],
    iphone: ['IPHONE'],
    home: ['HOME'],
    work: ['WORK'],
    main: ['MAIN'],
    pager: ['PAGER'],
    fax: ['FAX'],
    'home fax': ['HOME', 'FAX'],
    'work fax': ['WORK', 'FAX'],
    'other fax': ['OTHER', 'FAX'],
  },
  ADR: { home: ['HOME'], work: ['WORK'] },
  URL: { home: ['HOME'], work: ['WORK'] },
};

/** Apple's built-in labels, which Contacts shows translated. */
const APPLE_LABELS: Record<string, string> = {
  other: '_$!<Other>!$_',
  homepage: '_$!<HomePage>!$_',
};

type ListKind = 'EMAIL' | 'TEL' | 'ADR' | 'URL';

const LIST_FIELD: Record<ListKind, 'emails' | 'phones' | 'addresses' | 'urls'> = {
  EMAIL: 'emails',
  TEL: 'phones',
  ADR: 'addresses',
  URL: 'urls',
};

const normLabel = (label: string | null | undefined) => {
  const trimmed = label?.trim().toLowerCase();
  return trimmed ? trimmed : null;
};

const blank = (value: string | null | undefined) => {
  const trimmed = value?.trim();
  return trimmed ? trimmed : null;
};

/** An entry as the reader reports it, so requested and stored entries compare like for like. */
function entryKey(
  kind: ListKind,
  entry: EntryInput | AddressInput | LabelledValue | PostalAddress,
) {
  const label = normLabel(entry.label);
  const primary = entry.primary === true;
  if (kind === 'ADR') {
    const a = entry as AddressInput;
    return canonicalJson({
      label,
      primary,
      poBox: blank(a.poBox),
      extended: blank(a.extended),
      street: blank(a.street),
      city: blank(a.city),
      region: blank(a.region),
      postalCode: blank(a.postalCode),
      country: blank(a.country),
    });
  }
  const value = (entry as EntryInput).value.trim();
  return canonicalJson({ label, primary, value: kind === 'EMAIL' ? value.toLowerCase() : value });
}

class Card {
  lines: Line[];
  #nextGroup: number;

  constructor(data: string) {
    this.lines = toLines(data);
    const numbers = this.lines.map((l) => Number(/^item(\d+)$/.exec(l.group ?? '')?.[1] ?? 0));
    this.#nextGroup = Math.max(0, ...numbers) + 1;
  }

  newGroup(): string {
    return `item${this.#nextGroup++}`;
  }

  /** A property line plus the X-AB lines that share its group. */
  withAux(main: Line): Line[] {
    if (main.group === null) return [main];
    return [main, ...this.lines.filter((l) => l.group === main.group && AUX.has(l.name))];
  }

  /**
   * Replace every `name` property (and its grouped X-AB lines) with `block`, placed where the first
   * one was, or before `END:VCARD` if there was none.
   */
  replace(name: string, block: Line[]): void {
    const mains = this.lines.filter((l) => l.name === name);
    const groups = new Set<string | null>(mains.map((l) => l.group).filter((g) => g !== null));
    const doomed = new Set(
      this.lines.filter((l) => l.name === name || (AUX.has(l.name) && groups.has(l.group))),
    );
    let at = this.lines.findIndex((l) => doomed.has(l));
    if (at === -1) at = this.lines.findLastIndex((l) => l.name === 'END');
    if (at === -1) throw new ContactInputError('The stored contact is not a readable vCard.');
    const out: Line[] = [];
    this.lines.forEach((l, i) => {
      if (i === at) out.push(...block);
      if (!doomed.has(l)) out.push(l);
    });
    this.lines = out;
  }

  toString(): string {
    return serialize(this.lines);
  }
}

function parse(data: string): Contact {
  const parsed = parseVCard(data, '');
  if (!parsed) throw new ContactInputError('The stored contact is not a readable vCard.');
  return parsed.contact;
}

/** What the reader makes of one stored entry and its grouped label. */
function readEntry(card: Card, kind: ListKind, main: Line) {
  const mini = ['BEGIN:VCARD', 'VERSION:3.0', ...card.withAux(main).map((l) => l.raw), 'END:VCARD'];
  const contact = parse(mini.join('\r\n'));
  return kind === 'ADR' ? contact.addresses[0] : contact[LIST_FIELD[kind]][0];
}

function newEntryLines(card: Card, kind: ListKind, entry: EntryInput | AddressInput): Line[] {
  const label = normLabel(entry.label);
  const types = label === null ? undefined : TYPE_LABELS[kind][label];
  const params: string[] = kind === 'EMAIL' ? ['type=INTERNET'] : [];
  for (const type of types ?? []) params.push(`type=${type}`);
  if (entry.primary) params.push('type=pref');

  let value: string;
  if (kind === 'ADR') {
    const a = entry as AddressInput;
    value = structured([a.poBox, a.extended, a.street, a.city, a.region, a.postalCode, a.country]);
  } else {
    // URLs aren't TEXT: they're written as given (input validation keeps out , ; \ and newlines).
    const raw = (entry as EntryInput).value.trim();
    value = kind === 'URL' ? raw : escapeText(raw);
  }

  if (label === null || types) return [line(kind, params, value)];
  // Labels go unescaped: Apple's readers don't unescape X-ABLabel, so input keeps out , ; \.
  const group = card.newGroup();
  const original = entry.label?.trim() ?? label;
  return [
    line(kind, params, value, group),
    line('X-ABLabel', [], APPLE_LABELS[label] ?? original, group),
  ];
}

function replaceList(card: Card, kind: ListKind, wanted: (EntryInput | AddressInput)[]): void {
  const stored = card.lines
    .filter((l) => l.name === kind)
    .map((main) => {
      const entry = readEntry(card, kind, main);
      return { main, key: entry ? entryKey(kind, entry) : null };
    });
  const current = stored.map((s) => s.key).filter((k) => k !== null);
  const requested = wanted.map((w) => entryKey(kind, w));
  if (canonicalJson(current) === canonicalJson(requested)) return;

  const used = new Set<number>();
  const block = wanted.flatMap((entry, i) => {
    // Keep an unchanged entry's own lines, so its original label spelling and params survive.
    const match = stored.findIndex((s, j) => !used.has(j) && s.key === requested[i]);
    const kept = stored[match];
    if (match === -1 || !kept) return newEntryLines(card, kind, entry);
    used.add(match);
    return card.withAux(kept.main);
  });
  card.replace(kind, block);
}

/**
 * The new ORG line, or none once both the organization and department are cleared. Parts that don't
 * change, including units below the department, keep their stored text.
 */
function orgLines(
  card: Card,
  before: Contact,
  organization: string | null,
  department: string | null,
): Line[] {
  if (organization === null && department === null) return [];
  const stored = card.lines.find((l) => l.name === 'ORG');
  // Split on semicolons that aren't escaped.
  const units = stored ? (lineValue(stored.raw).match(/(?<=^|;)(?:\\.?|[^\\;])*/gs) ?? []) : [];
  const part = (value: string | null, old: string | null, raw: string | undefined) =>
    value === old && raw !== undefined ? raw : escapeText(value ?? '');
  const next = [
    part(organization, before.organization, units[0]),
    part(department, before.department, units[1]),
    ...units.slice(2),
  ];
  while (next.length > 1 && next.at(-1)?.trim() === '') next.pop();
  return [line('ORG', [], next.join(';'))];
}

function formatName(parts: (string | null)[]): string | null {
  const joined = parts.filter((p): p is string => p !== null).join(' ');
  return joined === '' ? null : joined;
}

function pick(field: string | null | undefined, current: string | null): string | null {
  return field === undefined ? current : blank(field);
}

/**
 * Apply `fields` to a stored vCard and return the new card. Doesn't touch REV or UID: those are
 * set at commit time by `stampCard`, so the preview stays deterministic.
 */
export function applyFields(data: string, fields: ContactFields): string {
  const card = new Card(data);
  const before = parse(data);
  const n = before.structuredName;

  const name = {
    prefix: pick(fields.prefix, n.prefix),
    given: pick(fields.given, n.given),
    middle: pick(fields.middle, n.middle),
    family: pick(fields.family, n.family),
    suffix: pick(fields.suffix, n.suffix),
  };
  const organization = pick(fields.organization, before.organization);
  const department = pick(fields.department, before.department);
  const nameChanged = canonicalJson(name) !== canonicalJson(n);
  const orgChanged = organization !== before.organization || department !== before.department;

  if (nameChanged) {
    card.replace('N', [
      line('N', [], structured([name.family, name.given, name.middle, name.prefix, name.suffix])),
    ]);
  }
  if (orgChanged) {
    card.replace('ORG', orgLines(card, before, organization, department));
  }
  if (nameChanged || orgChanged || !card.lines.some((l) => l.name === 'FN')) {
    const display =
      formatName([name.prefix, name.given, name.middle, name.family, name.suffix]) ?? organization;
    if (display === null) {
      throw new ContactInputError('A contact needs at least a name or an organization.');
    }
    // An org-only change keeps a display name the user chose (FN:Mum); only one that was built
    // from the old name or organization follows the new values.
    const oldDisplay =
      formatName([n.prefix, n.given, n.middle, n.family, n.suffix]) ?? before.organization;
    const hasFn = card.lines.some((l) => l.name === 'FN');
    const follows = nameChanged || before.name === oldDisplay;
    if (!hasFn || (follows && display !== before.name)) {
      card.replace('FN', [line('FN', [], escapeText(display))]);
    }
  }

  const scalar = (prop: string, value: string | null | undefined, current: string | null) => {
    if (value === undefined) return;
    const next = blank(value);
    if (next === current) return;
    card.replace(prop, next === null ? [] : [line(prop, [], escapeText(next))]);
  };
  scalar('NICKNAME', fields.nickname, before.nickname);
  scalar('TITLE', fields.jobTitle, before.jobTitle);
  scalar('NOTE', fields.note, before.note);

  if (fields.birthday !== undefined && blank(fields.birthday) !== before.birthday) {
    const bday = blank(fields.birthday);
    card.replace(
      'BDAY',
      bday === null
        ? []
        : bday.startsWith('--')
          ? // Apple's way of saying "no year".
            [line('BDAY', ['X-APPLE-OMIT-YEAR=1604', 'VALUE=date'], `1604${bday.slice(1)}`)]
          : [line('BDAY', ['VALUE=date'], bday)],
    );
  }

  if (fields.emails !== undefined) replaceList(card, 'EMAIL', fields.emails);
  if (fields.phones !== undefined) replaceList(card, 'TEL', fields.phones);
  if (fields.addresses !== undefined) replaceList(card, 'ADR', fields.addresses);
  if (fields.urls !== undefined) replaceList(card, 'URL', fields.urls);

  return card.toString();
}

/** A new vCard 3.0 (what iCloud stores) holding `fields`. UID and REV are added by `stampCard`. */
export function createCard(fields: ContactFields): string {
  const empty = ['BEGIN:VCARD', 'VERSION:3.0', 'PRODID:-//icloud-mcp//EN', 'N:;;;;', 'END:VCARD'];
  const card = new Card(applyFields(empty.join('\r\n'), fields));
  if (Object.values(parse(card.toString()).structuredName).every((p) => p === null)) {
    // No person's name: Contacts shows and sorts it as a company.
    card.replace('X-ABSHOWAS', [line('X-ABShowAs', [], 'COMPANY')]);
  }
  return card.toString();
}

/** Set REV to `now` and, for a new card, its UID. Done only when committing. */
export function stampCard(data: string, now: Date, uid?: string): string {
  const card = new Card(data);
  const rev = now.toISOString().replace(/\.\d{3}Z$/, 'Z');
  card.replace('REV', [line('REV', [], rev)]);
  if (uid !== undefined) card.replace('UID', [line('UID', [], escapeText(uid))]);
  return card.toString();
}

/** The fields a write can change, as the reader reports them. */
export function editable(contact: Contact): EditableContact {
  return Object.fromEntries(EDITABLE_FIELDS.map((f) => [f, contact[f]])) as EditableContact;
}

/** Field-by-field differences between two cards, for previews. */
export function diffContacts(
  before: Contact,
  after: Contact,
): Partial<Record<(typeof EDITABLE_FIELDS)[number], { from: unknown; to: unknown }>> {
  const changes: Partial<Record<(typeof EDITABLE_FIELDS)[number], { from: unknown; to: unknown }>> =
    {};
  for (const field of EDITABLE_FIELDS) {
    if (canonicalJson(before[field]) !== canonicalJson(after[field])) {
      changes[field] = { from: before[field], to: after[field] };
    }
  }
  return changes;
}

export { parse as parseContact };
