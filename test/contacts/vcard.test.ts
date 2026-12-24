import { describe, expect, it } from 'vitest';
import { matches, samePhone, parseVCard, summarize } from '../../src/tools/contacts/vcard.js';
import { acme, bob, group, jane } from './fixtures.js';

describe('parseVCard', () => {
  it('reads an Apple vCard with grouped labels', () => {
    const parsed = parseVCard(jane, 'card/jane.vcf');
    expect(parsed?.isGroup).toBe(false);
    expect(parsed?.contact).toEqual({
      id: 'card/jane.vcf',
      uid: 'jane-uid',
      name: 'Dr Jane Q Doe',
      structuredName: { prefix: 'Dr', given: 'Jane', middle: 'Q', family: 'Doe', suffix: null },
      nickname: 'JD',
      organization: 'Acme Ltd',
      department: 'Research',
      subDepartments: [],
      jobTitle: 'Chief Scientist',
      emails: [
        { label: 'other', value: 'jane@example.com', primary: true },
        { label: 'work', value: 'jane.doe@acme.example', primary: false },
      ],
      phones: [
        { label: 'mobile', value: '+44 7700 900123', primary: true },
        { label: 'studio', value: '020 7946 0000', primary: false },
      ],
      addresses: [
        {
          label: 'home',
          primary: true,
          poBox: null,
          extended: null,
          street: '1 High St',
          city: 'London',
          region: null,
          postalCode: 'N1 1AA',
          country: 'United Kingdom',
        },
      ],
      urls: [{ label: 'homepage', value: 'https://jane.example.com', primary: true }],
      birthday: '1980-02-29',
      dates: [{ label: 'anniversary', value: '2010-06-12', primary: true }],
      relatedNames: [{ label: 'spouse', value: 'John Doe', primary: true }],
      note: 'Met at the conference\nLikes tea',
      hasPhoto: true,
      updated: '2026-01-01T00:00:00Z',
    });
  });

  it('unescapes semicolons in plain text, but not an escaped backslash before one', () => {
    const card = bob
      .replace('FN:Bob Builder', String.raw`FN:Bob\; Builder`)
      .replace(
        'UID:',
        [
          String.raw`item1.NICKNAME:B\;B`,
          String.raw`TITLE;X-A="p:q":Dev\; Ops\, QA`,
          'NOTE:one\\\r\n ; two\\\\\\; three\\\\n four\\nfive',
          'UID:',
        ].join('\r\n'),
      );
    expect(parseVCard(card, 'x')?.contact).toMatchObject({
      name: 'Bob; Builder',
      nickname: 'B;B',
      jobTitle: 'Dev; Ops, QA',
      note: 'one; two\\; three\\n four\nfive',
    });
  });

  it('labels fax numbers as fax', () => {
    const card = bob.replace(
      'UID:',
      [
        'TEL;type=WORK;type=FAX:1',
        'TEL;type=FAX;type=HOME;type=pref:2',
        'TEL;type=FAX:3',
        'TEL;type=OTHER;type=FAX:4',
        'item1.TEL:5',
        'item1.X-ABLabel:_$!<WorkFAX>!$_',
        'TEL;type=WORK;type=VOICE:6',
        'UID:',
      ].join('\r\n'),
    );
    expect(parseVCard(card, 'x')?.contact.phones.map((p) => p.label)).toEqual([
      'work fax',
      'home fax',
      'fax',
      'other fax',
      'work fax',
      'work',
    ]);
  });

  it('names a company card after its organization', () => {
    expect(parseVCard(acme, 'card/acme.vcf')?.contact.name).toBe('Acme Ltd');
  });

  it('treats Apple’s 1604 birthday year as unknown', () => {
    expect(parseVCard(bob, 'card/bob.vcf')?.contact.birthday).toBe('--03-15');
  });

  it('flags groups', () => {
    expect(parseVCard(group, 'card/group.vcf')?.isGroup).toBe(true);
  });

  it('returns null for something that is not a vCard', () => {
    expect(parseVCard('not a vcard', 'x')).toBeNull();
    expect(parseVCard('BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n', 'x')).toBeNull();
  });

  it('summarizes to the search fields', () => {
    const contact = parseVCard(bob, 'card/bob.vcf')!.contact;
    expect(summarize(contact)).toEqual({
      id: 'card/bob.vcf',
      name: 'Bob Builder',
      organization: null,
      emails: [{ label: 'home', value: 'bob@example.org', primary: false }],
      phones: [],
    });
  });
});

describe('matches', () => {
  const contact = parseVCard(jane, 'card/jane.vcf')!.contact;

  it.each([
    'jane',
    'DOE',
    'jane acme',
    'chief',
    'jane.doe@acme',
    '7700 900123',
    '7700900123',
    'jd',
    'Doe, Jane',
    'JANÉ',
    '07700 900123',
    '07700900123',
    '(07700) 900-123',
    '+44 7700 900123',
    '+447700900123',
    '00447700900123',
    '+44 20 7946 0000',
    '02079460000',
  ])('matches %s', (query) => {
    expect(matches(contact, query)).toBe(true);
  });

  it.each(['bob', 'jane bob', '999', 'london', '07700 900124', '+44 7700 900999', '+1 7700 900'])(
    'does not match %s',
    (query) => {
      expect(matches(contact, query)).toBe(false);
    },
  );
});

describe('samePhone', () => {
  it.each([
    ['+44 7700 900123', '07700 900123'],
    ['07700900123', '(07700) 900-123'],
    ['0800 123 456', '0800123456'],
  ])('%s is %s', (a, b) => {
    expect(samePhone(a, b)).toBe(true);
  });

  it.each([
    ['+44 7700 900123', '07700 900124'],
    ['123', '0123'],
    ['', ''],
  ])('%s is not %s', (a, b) => {
    expect(samePhone(a, b)).toBe(false);
  });
});
