import { z } from 'zod';
import { parseVCard } from '../../src/tools/contacts/vcard.js';
import {
  applyFields,
  ContactInputError,
  createCard,
  type ContactFields,
} from '../../src/tools/contacts/vcardWrite.js';
import type { ParityCase } from './protocol.js';
import type { Random } from './random.js';

const ReadInput = z.object({ vcard: z.string() });
const WriteInput = z.object({
  vcard: z.string().optional(),
  fields: z.record(z.string(), z.unknown()),
});

/** `contacts.read`: one stored vCard as the contact tools show it, or `null` if unreadable. */
export function contactsRead(raw: unknown): unknown {
  return parseVCard(ReadInput.parse(raw).vcard, 'card/x.vcf');
}

/** `contacts.write`: the vCard a create (no `vcard`) or an update would save, before REV and UID. */
export function contactsWrite(raw: unknown): unknown {
  const { vcard, fields } = WriteInput.parse(raw);
  try {
    const changes = fields as ContactFields;
    return { vcard: vcard === undefined ? createCard(changes) : applyFields(vcard, changes) };
  } catch (error) {
    return error instanceof ContactInputError ? { refused: error.message } : { error: true };
  }
}

/** Values already escaped, as a card would hold them. */
const STORED = [
  'Smith',
  'Zoë',
  'O\\, Brien',
  'semi\\;colon',
  'back\\\\slash',
  'back\\\\\\;both',
  'two\\nlines',
  '  spaced  ',
  '',
  '日本 太郎',
  '👩‍👩‍👧 family',
  'a very long value that needs folding because it is much longer than one line of seventy-five',
];
/** Values as a caller sends them. */
const SENT = [
  'Smith',
  'Zoë',
  'semi;colon, comma',
  'back\\slash',
  'two\nlines',
  '  spaced  ',
  '日本 太郎',
  '👩‍👩‍👧 a long value with an emoji family in it, which has to be folded without splitting them',
];
const LABELS = [
  ...['home', 'work', 'mobile', 'iPhone', 'main', 'pager', 'home fax', 'work fax', 'other fax'],
  ...['fax', 'homepage', 'other', 'Studio', 'Été'],
];
const APPLE = ['_$!<Other>!$_', '_$!<HomePage>!$_', '_$!<HomeFAX>!$_', '_$!<Mobile>!$_', 'Studio'];

function storedCard(random: Random): string {
  const text = () => random.pick(STORED);
  const lines = [
    'BEGIN:VCARD',
    `VERSION:${random.pick(['3.0', '3.0', '3.0', '4.0', '2.1'])}`,
    `N:${[text(), text(), text(), text(), text()].slice(0, random.int(1, 5)).join(';')}`,
  ];
  if (random.chance(0.85)) lines.push(`FN:${text()}`);
  if (random.chance(0.4))
    lines.push(`ORG:${[text(), text(), text()].slice(0, random.int(1, 3)).join(';')}`);
  if (random.chance(0.3)) lines.push(`TITLE:${text()}`);
  if (random.chance(0.3)) lines.push(`NICKNAME:${text()}`);
  if (random.chance(0.4)) lines.push(`NOTE:${text()}`);
  if (random.chance(0.15)) lines.push('X-ABShowAs:COMPANY');
  if (random.chance(0.05)) lines.push('X-ADDRESSBOOKSERVER-KIND:group');

  let item = 0;
  const entry = (name: string, params: string, value: string) => {
    if (random.chance(0.35)) {
      item++;
      lines.push(`item${item}.${name}${params}:${value}`);
      if (random.chance(0.8)) lines.push(`item${item}.X-ABLabel:${random.pick(APPLE)}`);
      if (name === 'ADR' && random.chance(0.5)) lines.push(`item${item}.X-ABADR:gb`);
    } else lines.push(`${name}${params}:${value}`);
  };
  const types = (...options: string[]) => {
    const chosen = random.sample(options, random.int(0, 3));
    if (random.chance(0.2) && chosen.length > 1) return `;TYPE=${chosen.join(',')}`;
    if (random.chance(0.1) && chosen.length > 0) return `;TYPE="${chosen.join(',')}"`;
    return chosen.map((t) => `;type=${t}`).join('');
  };
  for (let i = random.int(0, 3); i > 0; i--) {
    entry('EMAIL', types('INTERNET', 'HOME', 'WORK', 'pref'), `person${i}@example.com`);
  }
  for (let i = random.int(0, 3); i > 0; i--) {
    const number = random.pick([
      '+44 7700 900123',
      '020 7946 0000',
      '(555) 010-0199',
      'tel:+15550100',
    ]);
    entry('TEL', types('CELL', 'VOICE', 'HOME', 'WORK', 'FAX', 'IPHONE', 'MAIN', 'pref'), number);
  }
  if (random.chance(0.4)) {
    entry(
      'ADR',
      types('HOME', 'WORK', 'pref'),
      `;;1 High St\\nFlat 2;${text()};;N1 1AA;United Kingdom`,
    );
  }
  if (random.chance(0.3)) entry('URL', types('HOME', 'WORK', 'pref'), 'https://example.com/a?b=c');
  if (random.chance(0.4)) {
    lines.push(
      random.pick([
        'BDAY:1980-02-29',
        'BDAY;VALUE=date:1980-02-29',
        'BDAY;X-APPLE-OMIT-YEAR=1604:1604-03-15',
        'BDAY:19800229',
        'BDAY:--0315',
        'BDAY:1980-02-29T00:00:00Z',
        'BDAY:unknown',
      ]),
    );
  }
  if (random.chance(0.2)) entry('X-ABDATE', ';type=pref', '2010-06-12');
  if (random.chance(0.2)) entry('X-ABRELATEDNAMES', '', text());
  if (random.chance(0.15)) lines.push('PHOTO;ENCODING=b;TYPE=JPEG:/9j/4AAQSkZJRgABAQAAAQABAAD');
  if (random.chance(0.3))
    lines.push('X-SOCIALPROFILE;type=example;x-user=me:https://example.com/me');
  lines.push('UID:card-1', 'REV:2026-01-01T00:00:00Z', 'END:VCARD');

  if (random.chance(0.05)) lines.splice(random.int(0, lines.length - 1), 1);
  if (random.chance(0.05)) lines.splice(random.int(1, lines.length - 1), 0, 'not a content line');
  const eol = random.chance(0.1) ? '\n' : '\r\n';
  return lines
    .map((line) =>
      line.length > 75 && random.chance(0.8)
        ? `${line.slice(0, 74)}${eol} ${line.slice(74)}`
        : line,
    )
    .join(eol)
    .concat(eol);
}

function sentFields(random: Random, nullable: boolean): Record<string, unknown> {
  const text = () => (nullable && random.chance(0.2) ? null : random.pick(SENT));
  const list = (make: () => object) =>
    Array.from({ length: random.int(0, 3) }, () => ({
      ...(random.chance(0.8) ? { label: random.pick(LABELS) } : {}),
      ...make(),
      ...(random.chance(0.3) ? { primary: random.chance(0.7) } : {}),
    }));
  const options: Record<string, () => unknown> = {
    prefix: text,
    given: text,
    middle: text,
    family: text,
    suffix: text,
    nickname: text,
    organization: text,
    department: text,
    jobTitle: text,
    note: text,
    birthday: () =>
      nullable && random.chance(0.2) ? null : random.pick(['1980-02-29', '--03-15']),
    emails: () => list(() => ({ value: `person${random.int(1, 4)}@example.com` })),
    phones: () => list(() => ({ value: random.pick(['+44 7700 900123', '020 7946 0000']) })),
    urls: () => list(() => ({ value: 'https://example.com/a?b=c' })),
    addresses: () =>
      list(() => ({
        street: '1 High St\nFlat 2',
        city: random.pick(SENT),
        country: 'United Kingdom',
      })),
  };
  const names = random.sample(Object.keys(options), random.int(1, 5));
  return Object.fromEntries(names.map((name) => [name, options[name]?.()]));
}

export function contactsReadCase(random: Random, id: string): ParityCase {
  return { id, op: 'contacts.read', input: { vcard: storedCard(random) } };
}

export function contactsWriteCase(random: Random, id: string): ParityCase {
  const update = random.chance(0.75);
  const fields = sentFields(random, update);
  return {
    id,
    op: 'contacts.write',
    input: { ...(update ? { vcard: storedCard(random) } : {}), fields },
    tags: [update ? 'update' : 'create', ...Object.keys(fields)],
  };
}
