import { describe, expect, it } from 'vitest';
import { parseVCard } from '../../src/tools/contacts/vcard.js';
import {
  applyFields,
  createCard,
  diffContacts,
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

  describe('organization units below the department', () => {
    const withOrg = (org: string) => bob.replace('UID:', () => `ORG:${org}\r\nUID:`);
    const deep = withOrg(String.raw`Acme\, Inc;Eng,R\;D;Team A;Squad\;1`);

    it('keeps them when the department or organization changes', () => {
      const ops = applyFields(deep, { department: 'Ops' });
      expect(ops).toContain(String.raw`ORG:Acme\, Inc;Ops;Team A;Squad\;1` + '\r\n');
      expect(contactOf(ops)).toMatchObject({
        organization: 'Acme, Inc',
        department: 'Ops',
        subDepartments: ['Team A', 'Squad;1'],
      });
      expect(applyFields(deep, { organization: 'Globex' })).toContain(
        String.raw`ORG:Globex;Eng,R\;D;Team A;Squad\;1` + '\r\n',
      );
      expect(applyFields(deep, { department: null })).toContain(
        String.raw`ORG:Acme\, Inc;;Team A;Squad\;1` + '\r\n',
      );
    });

    it('shows them going when both are cleared', () => {
      const data = applyFields(deep, { organization: null, department: null });
      expect(data).not.toContain('ORG:');
      expect(diffContacts(contactOf(deep), contactOf(data)).subDepartments).toEqual({
        from: ['Team A', 'Squad;1'],
        to: [],
      });
    });

    it('keeps parts holding a line separator or a stray backslash', () => {
      expect(applyFields(withOrg('A\u2028B;Eng;T\\'), { department: 'Ops' })).toContain(
        'ORG:A\u2028B;Ops;T\\\r\n',
      );
    });

    it('drops empty trailing parts', () => {
      expect(applyFields(withOrg('Acme;Eng;'), { department: null })).toContain('ORG:Acme\r\n');
    });
  });

  it('round-trips semicolons and backslashes without adding more', () => {
    const fields = { note: 'a; b\\; c\\', jobTitle: 'Dev; Ops', nickname: 'B;B' };
    const once = applyFields(bob, fields);
    expect(contactOf(once)).toMatchObject(fields);
    expect(applyFields(once, fields)).toBe(once);
    const edited = applyFields(once, { note: `${contactOf(once).note} d` });
    expect(contactOf(edited).note).toBe('a; b\\; c\\ d');
  });

  it('writes fax labels as types and keeps stored fax lines', () => {
    const stored = bob.replace('UID:', 'TEL;type=WORK;type=FAX;type=VOICE:1\r\nUID:');
    const data = applyFields(stored, {
      phones: [
        { label: 'work fax', value: '1' },
        { label: 'Home Fax', value: '2' },
        { label: 'fax', value: '3' },
      ],
    });
    expect(data).toContain('TEL;type=WORK;type=FAX;type=VOICE:1\r\n');
    expect(data).toContain('TEL;type=HOME;type=FAX:2\r\n');
    expect(data).toContain('TEL;type=FAX:3\r\n');
    expect(contactOf(data).phones.map((p) => p.label)).toEqual(['work fax', 'home fax', 'fax']);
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
