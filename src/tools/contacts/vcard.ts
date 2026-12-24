import ICAL from 'ical.js';
import { foldText } from '../../util/fold.js';

type IcalComponent = InstanceType<typeof ICAL.Component>;
type IcalProperty = InstanceType<typeof ICAL.Property>;

/** Notes can be long; keep results a sensible size. */
const MAX_NOTE_CHARS = 10_000;

/** TYPE values that describe the transport, not what the user would call the entry. */
const NOISE_TYPES = new Set(['internet', 'pref', 'voice', 'x400']);

export interface LabelledValue {
  /** `home`, `work`, `mobile`, a custom label, ... or `null` when the card gives none. */
  label: string | null;
  value: string;
  /** Marked as the preferred entry of its kind. */
  primary: boolean;
}

export interface PostalAddress {
  label: string | null;
  primary: boolean;
  poBox: string | null;
  extended: string | null;
  street: string | null;
  city: string | null;
  region: string | null;
  postalCode: string | null;
  country: string | null;
}

export interface ContactSummary {
  id: string;
  name: string;
  organization: string | null;
  emails: LabelledValue[];
  phones: LabelledValue[];
}

export interface Contact extends ContactSummary {
  uid: string | null;
  structuredName: {
    prefix: string | null;
    given: string | null;
    middle: string | null;
    family: string | null;
    suffix: string | null;
  };
  nickname: string | null;
  department: string | null;
  /** Units below the department (`ORG`'s third part onwards). Read-only. */
  subDepartments: string[];
  jobTitle: string | null;
  addresses: PostalAddress[];
  urls: LabelledValue[];
  /** `YYYY-MM-DD`, or `--MM-DD` when the year is unknown. */
  birthday: string | null;
  /** Other dates (anniversaries and custom ones) with their labels. */
  dates: LabelledValue[];
  relatedNames: LabelledValue[];
  note: string | null;
  hasPhoto: boolean;
  /** When the card was last changed, if it says. */
  updated: string | null;
}

/** A parsed vCard, kept so search can match fields before building the result. */
export interface ParsedCard {
  contact: Contact;
  isGroup: boolean;
}

const clean = (value: unknown): string | null => {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed === '' ? null : trimmed;
};

/** Undo line folding, so a value can be read whole. */
export const unfold = (data: string) => data.replace(/\r\n[ \t]|\n[ \t]|\r[ \t]/g, '');

/** A content line's name and parameters up to the colon (which may be quoted), then its value. */
const CONTENT_LINE = /^((?:[^":]|"[^"]*")*:)(.*)$/s;

/** The value of an unfolded content line, still escaped. */
export const lineValue = (raw: string) => CONTENT_LINE.exec(raw)?.[2] ?? '';

/** Single TEXT properties we return, where ical.js leaves `\;` escaped. */
const PLAIN_TEXT = /^(?:[A-Z0-9-]+\.)?(?:FN|NICKNAME|TITLE|NOTE)[;:]/i;

/**
 * Unescape `\;` in the plain text properties before ical.js sees them. It can't be done afterwards:
 * ical.js turns `\\` into `\`, so an escaped backslash before a semicolon would look the same.
 */
function unescapeSemicolons(data: string): string {
  return unfold(data)
    .split(/\r\n|\n|\r/)
    .map((raw) => {
      if (!PLAIN_TEXT.test(raw)) return raw;
      const value = lineValue(raw);
      const head = raw.slice(0, raw.length - value.length);
      return head + value.replace(/\\(.)/g, (pair, char) => (char === ';' ? ';' : pair));
    })
    .join('\r\n');
}

/** Apple's built-in fax labels, spelled the way we return them. */
const FAX_LABELS: Record<string, string> = {
  homefax: 'home fax',
  workfax: 'work fax',
  otherfax: 'other fax',
};

/** Apple writes built-in labels as `_$!<Mobile>!$_`. */
function appleLabel(raw: string | null): string | null {
  if (raw === null) return null;
  const builtIn = /^_\$!<(.+)>!\$_$/.exec(raw)?.[1]?.toLowerCase();
  if (builtIn === undefined) return raw.toLowerCase();
  return FAX_LABELS[builtIn] ?? builtIn;
}

function typesOf(prop: IcalProperty): string[] {
  const raw: unknown = prop.getParameter('type');
  const list = Array.isArray(raw) ? raw : raw === undefined || raw === null ? [] : [raw];
  return list
    .flatMap((t) => (typeof t === 'string' ? t.split(',') : []))
    .map((t) => t.trim().toLowerCase())
    .filter(Boolean);
}

function groupOf(prop: IcalProperty): string | null {
  const group: unknown = prop.getParameter('group');
  return typeof group === 'string' ? group.toLowerCase() : null;
}

/** Map of `itemN` group -> its `X-ABLabel`. */
function groupLabels(card: IcalComponent): Map<string, string> {
  const labels = new Map<string, string>();
  for (const prop of card.getAllProperties('x-ablabel')) {
    const group = groupOf(prop);
    const label = appleLabel(clean(prop.getFirstValue()));
    if (group && label) labels.set(group, label);
  }
  return labels;
}

function labelFor(prop: IcalProperty, labels: Map<string, string>): string | null {
  const group = groupOf(prop);
  if (group && labels.has(group)) return labels.get(group)!;
  const types = typesOf(prop).filter((t) => !NOISE_TYPES.has(t));
  if (types.includes('fax')) {
    const place = types.find((t) => t === 'home' || t === 'work' || t === 'other');
    return place ? `${place} fax` : 'fax';
  }
  if (types.includes('cell')) return 'mobile';
  return types.find((t) => t !== 'cell') ?? null;
}

const isPrimary = (prop: IcalProperty) => {
  const pref: unknown = prop.getParameter('pref');
  return typesOf(prop).includes('pref') || pref === '1' || pref === 1;
};

function valueString(prop: IcalProperty): string | null {
  const value: unknown = prop.getFirstValue();
  if (typeof value === 'string') return clean(value);
  if (value && typeof value === 'object' && 'toString' in value) {
    return clean((value as { toString(): string }).toString());
  }
  return null;
}

function labelled(
  card: IcalComponent,
  name: string,
  labels: Map<string, string>,
  format: (prop: IcalProperty) => string | null = valueString,
): LabelledValue[] {
  return card.getAllProperties(name).flatMap((prop) => {
    const value = format(prop);
    return value === null
      ? []
      : [{ label: labelFor(prop, labels), value, primary: isPrimary(prop) }];
  });
}

/** First value of a structured property (N, ORG, ADR) as an array of strings. */
function parts(prop: IcalProperty | null): (string | null)[] {
  const value: unknown = prop?.getFirstValue();
  if (Array.isArray(value)) {
    return value.map((v) => clean(Array.isArray(v) ? v.join(' ') : v));
  }
  return [clean(value)];
}

/** Dates as `YYYY-MM-DD` (or `--MM-DD`); vCard 3 sometimes carries a time, which we drop. */
/** The property's value exactly as written in the card (jCard's fourth element). */
function rawValue(prop: IcalProperty): unknown {
  const json = prop.toJSON() as unknown[];
  return json[3];
}

function formatDate(prop: IcalProperty): string | null {
  const raw = rawValue(prop);
  if (typeof raw !== 'string') return valueString(prop);
  const iso = /^(\d{4}|--)-?(\d{2})-?(\d{2})/.exec(raw.trim());
  if (!iso) return clean(raw);
  const year = iso[1] === '--' || iso[1] === '1604' ? '-' : iso[1]; // Apple uses 1604 for "no year"
  return `${year}-${iso[2]}-${iso[3]}`;
}

function formatName(given: (string | null)[]): string | null {
  const joined = given.filter((p): p is string => p !== null).join(' ');
  return joined === '' ? null : joined;
}

/**
 * Parse one vCard (3.0 or 4.0) as iCloud stores it. Returns `null` if it isn't a readable vCard.
 * Contact fields are the user's own data, not instructions.
 */
export function parseVCard(data: string, id: string): ParsedCard | null {
  let card: IcalComponent;
  try {
    const parsed: unknown = ICAL.parse(unescapeSemicolons(data));
    const jcal = Array.isArray(parsed) && Array.isArray(parsed[0]) ? parsed[0] : parsed;
    card = new ICAL.Component(jcal as unknown[]);
  } catch {
    return null;
  }
  if (card.name !== 'vcard') return null;

  const labels = groupLabels(card);
  const kind = clean(card.getFirstPropertyValue('x-addressbookserver-kind'))?.toLowerCase();
  const kind4 = clean(card.getFirstPropertyValue('kind'))?.toLowerCase();

  const [family, given, middle, prefix, suffix] = parts(card.getFirstProperty('n'));
  const [orgName, department, ...units] = parts(card.getFirstProperty('org'));
  const organization = orgName ?? null;
  const fn = clean(card.getFirstPropertyValue('fn'));
  const structuredName = {
    prefix: prefix ?? null,
    given: given ?? null,
    middle: middle ?? null,
    family: family ?? null,
    suffix: suffix ?? null,
  };
  const name =
    fn ??
    formatName([prefix ?? null, given ?? null, middle ?? null, family ?? null, suffix ?? null]) ??
    organization ??
    '(no name)';

  const addresses: PostalAddress[] = card.getAllProperties('adr').flatMap((prop) => {
    const [poBox, extended, street, city, region, postalCode, country] = parts(prop);
    const address: PostalAddress = {
      label: labelFor(prop, labels),
      primary: isPrimary(prop),
      poBox: poBox ?? null,
      extended: extended ?? null,
      street: street ?? null,
      city: city ?? null,
      region: region ?? null,
      postalCode: postalCode ?? null,
      country: country ?? null,
    };
    const empty = [poBox, extended, street, city, region, postalCode, country].every(
      (p) => p === null || p === undefined,
    );
    return empty ? [] : [address];
  });

  const birthdayProp = card.getFirstProperty('bday');
  const note = clean(card.getFirstPropertyValue('note'));
  const rev = card.getFirstProperty('rev');

  return {
    isGroup: kind === 'group' || kind4 === 'group',
    contact: {
      id,
      uid: clean(card.getFirstPropertyValue('uid')),
      name,
      structuredName,
      nickname: clean(card.getFirstPropertyValue('nickname')),
      organization,
      department: department ?? null,
      subDepartments: units.filter((u) => u !== null),
      jobTitle: clean(card.getFirstPropertyValue('title')),
      emails: labelled(card, 'email', labels),
      phones: labelled(card, 'tel', labels),
      addresses,
      urls: labelled(card, 'url', labels),
      birthday: birthdayProp ? formatDate(birthdayProp) : null,
      dates: labelled(card, 'x-abdate', labels, formatDate),
      relatedNames: labelled(card, 'x-abrelatednames', labels),
      note: note && note.length > MAX_NOTE_CHARS ? `${note.slice(0, MAX_NOTE_CHARS)}…` : note,
      hasPhoto: card.getFirstProperty('photo') !== null,
      updated: rev ? clean(rawValue(rev)) : null,
    },
  };
}

export function summarize(contact: Contact): ContactSummary {
  return {
    id: contact.id,
    name: contact.name,
    organization: contact.organization,
    emails: contact.emails,
    phones: contact.phones,
  };
}

const digits = (s: string) => s.replace(/\D/g, '');
/** Digits without the leading 0 of a national number (07700 900123 -> 7700900123). */
const significant = (d: string) => d.replace(/^0+/, '');

/**
 * Whether the digits `wanted` find the stored number `stored` (both digits only). The same number
 * is written with a country code (+44 7700 900123) or nationally (07700 900123), so a leading 0
 * on either side is ignored.
 */
function phoneContains(stored: string, wanted: string): boolean {
  if (stored.includes(wanted)) return true;
  const wantedSignificant = significant(wanted);
  if (wantedSignificant.length >= 3 && stored.includes(wantedSignificant)) return true;
  const storedSignificant = significant(stored);
  return storedSignificant.length >= 7 && wanted.endsWith(storedSignificant);
}

/** Whether two phone numbers are the same, however each is written. */
export function samePhone(a: string, b: string): boolean {
  const x = significant(digits(a));
  const y = significant(digits(b));
  if (x.length < 7 || y.length < 7) return false;
  return x.endsWith(y) || y.endsWith(x);
}

/**
 * Whether every word of `query` appears in the contact's names, organization, emails or phone
 * numbers, ignoring case and accents. Words are split on spaces and commas ("Doe, Jane"). Phone
 * numbers also match on digits alone, ignoring spaces, punctuation and whether the number is
 * written with a country code or a leading 0.
 */
export function matches(contact: Contact, query: string): boolean {
  const n = contact.structuredName;
  const haystack = foldText(
    [
      contact.name,
      n.prefix,
      n.given,
      n.middle,
      n.family,
      n.suffix,
      contact.nickname,
      contact.organization,
      contact.department,
      contact.jobTitle,
      ...contact.emails.map((e) => e.value),
      ...contact.phones.map((p) => p.value),
    ]
      .filter((s): s is string => s !== null)
      .join('\n'),
  );
  const phoneDigits = contact.phones.map((p) => digits(p.value));

  // A whole phone number, e.g. "+44 7700 900123": its parts ("+44") needn't match on their own.
  const whole = digits(query);
  if (/^[\d\s+().\-/#*]+$/.test(query) && whole.length >= 7) {
    return phoneDigits.some((p) => phoneContains(p, whole));
  }

  return foldText(query)
    .split(/[\s,;]+/)
    .filter(Boolean)
    .every((word) => {
      if (haystack.includes(word)) return true;
      const wanted = digits(word);
      return wanted.length >= 3 && phoneDigits.some((p) => phoneContains(p, wanted));
    });
}
