import { describe, expect, it } from 'vitest';
import { parseVCard } from '../../src/tools/contacts/vcard.js';
import {
  applyFields,
  createCard,
  escapeText,
  stampCard,
} from '../../src/tools/contacts/vcardWrite.js';
import { bob, jane } from './fixtures.js';

const contactOf = (data: string) => parseVCard(data, 'card/x.vcf')!.contact;

describe('vCard writing', () => {
  it('escapes text so values stay on one property', () => {
    expect(escapeText('a\\b,c;d\r\ne\nf')).toBe(String.raw`a\\b\,c\;d\ne\nf`);
  });

  it('leaves a card unchanged when nothing differs', () => {
    expect(applyFields(jane, { given: 'Jane', jobTitle: 'Chief Scientist' })).toBe(jane);
  });

  it('keeps a custom display name when only the organization changes', () => {
    const mum = bob.replace('FN:Bob Builder', 'FN:Mum');
    const data = applyFields(mum, { organization: 'Acme' });
    expect(data).toContain('FN:Mum\r\n');
    expect(contactOf(data)).toMatchObject({ name: 'Mum', organization: 'Acme' });
  });

  it('updates a display name built from the name when the name changes', () => {
    const data = applyFields(bob, { given: 'Robert' });
    expect(contactOf(data).name).toBe('Robert Builder');
    const custom = applyFields(bob.replace('FN:Bob Builder', 'FN:Mum'), { given: 'Robert' });
    expect(contactOf(custom).name).toBe('Robert Builder');
  });

  it('keeps an organization-only display name in step with the organization', () => {
    const acme = bob.replace('N:Builder;Bob;;;', 'N:;;;;').replace('FN:Bob Builder', 'FN:Acme');
    const data = applyFields(`${acme.replace('END:VCARD', 'ORG:Acme\r\nEND:VCARD')}`, {
      organization: 'Acme Ltd',
    });
    expect(contactOf(data)).toMatchObject({ name: 'Acme Ltd', organization: 'Acme Ltd' });
  });

  it('round-trips commas, newlines and long values through the reader', () => {
    const note = `${'word '.repeat(60)}\nnext line, with comma`;
    const data = createCard({
      family: "O'Brien, Jr",
      organization: 'A, B & C',
      note,
      addresses: [{ street: '1 High St\nRear', city: 'Bath', country: 'UK' }],
    });
    expect(data.split('\r\n').every((l) => Array.from(l).length <= 75)).toBe(true);
    expect(contactOf(data)).toMatchObject({
      name: "O'Brien, Jr",
      organization: 'A, B & C',
      note: note.trim(),
      addresses: [{ street: '1 High St\nRear', city: 'Bath', country: 'UK' }],
    });
  });

  it('keeps unchanged entries as stored and adds new labelled ones in a fresh group', () => {
    const data = applyFields(jane, {
      emails: [
        { label: 'work', value: 'jane.doe@acme.example' },
        { label: 'Book Club', value: 'jane@books.example', primary: true },
      ],
    });
    expect(data).toContain('EMAIL;type=INTERNET;type=WORK:jane.doe@acme.example\r\n');
    expect(data).toContain('item7.EMAIL;type=INTERNET;type=pref:jane@books.example\r\n');
    expect(data).toContain('item7.X-ABLabel:Book Club\r\n');
    expect(data).not.toContain('jane@example.com');
    // item1's label went with its email; other groups' labels stayed.
    expect(data).not.toContain('item1.');
    expect(data).toContain('item2.X-ABLabel:Studio');
    expect(contactOf(data).emails).toEqual([
      { label: 'work', value: 'jane.doe@acme.example', primary: false },
      { label: 'book club', value: 'jane@books.example', primary: true },
    ]);
  });

  it('writes Apple labels for built-in names and type values for standard ones', () => {
    const data = applyFields(bob, {
      phones: [
        { label: 'mobile', value: '07700 900000' },
        { label: 'other', value: '01234 567890' },
      ],
      urls: [{ label: 'homepage', value: 'https://bob.example' }],
    });
    expect(contactOf(data)).toMatchObject({
      phones: [
        { label: 'mobile', value: '07700 900000' },
        { label: 'other', value: '01234 567890' },
      ],
      urls: [{ label: 'homepage', value: 'https://bob.example' }],
    });
    expect(data).toContain('X-ABLabel:_$!<Other>!$_');
  });

  it('writes birthdays without a year the way Apple does', () => {
    const data = applyFields(bob, { birthday: '--12-25' });
    expect(data).toContain('BDAY;X-APPLE-OMIT-YEAR=1604;VALUE=date:1604-12-25\r\n');
    expect(contactOf(data).birthday).toBe('--12-25');
    expect(contactOf(applyFields(bob, { birthday: null })).birthday).toBeNull();
  });

  it('recomputes the display name when the name changes, and refuses to leave none', () => {
    expect(contactOf(applyFields(bob, { given: null, organization: 'Bob Co' })).name).toBe(
      'Builder',
    );
    expect(() => applyFields(bob, { given: null, family: null })).toThrow(
      /name or an organization/,
    );
  });

  it('stamps REV and UID', () => {
    const data = stampCard(applyFields(jane, {}), new Date('2026-12-03T10:00:00.123Z'), 'NEW');
    expect(data).toContain('REV:2026-12-03T10:00:00Z\r\n');
    expect(data).toContain('UID:NEW\r\n');
    expect(data).not.toContain('UID:jane-uid');
    expect(data.match(/^REV:/gm)).toHaveLength(1);
  });
});
