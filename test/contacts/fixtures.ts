const crlf = (lines: string[]) => lines.join('\r\n') + '\r\n';

/** An iPhone-style vCard 3.0 with Apple's grouped labels. */
export const jane = crlf([
  'BEGIN:VCARD',
  'VERSION:3.0',
  'PRODID:-//Apple Inc.//iPhone OS 18.0//EN',
  'N:Doe;Jane;Q;Dr;',
  'FN:Dr Jane Q Doe',
  'NICKNAME:JD',
  'ORG:Acme Ltd;Research;',
  'TITLE:Chief Scientist',
  'item1.EMAIL;type=INTERNET;type=pref:jane@example.com',
  'item1.X-ABLabel:_$!<Other>!$_',
  'EMAIL;type=INTERNET;type=WORK:jane.doe@acme.example',
  'TEL;type=CELL;type=VOICE;type=pref:+44 7700 900123',
  'item2.TEL:020 7946 0000',
  'item2.X-ABLabel:Studio',
  'item3.ADR;type=HOME;type=pref:;;1 High St;London;;N1 1AA;United Kingdom',
  'item3.X-ABADR:gb',
  'item4.URL;type=pref:https://jane.example.com',
  'item4.X-ABLabel:_$!<HomePage>!$_',
  'BDAY;VALUE=date:1980-02-29',
  'item5.X-ABDATE;type=pref:2010-06-12',
  'item5.X-ABLabel:_$!<Anniversary>!$_',
  'item6.X-ABRELATEDNAMES;type=pref:John Doe',
  'item6.X-ABLabel:_$!<Spouse>!$_',
  'NOTE:Met at the conference\\nLikes tea',
  'PHOTO;ENCODING=b;TYPE=JPEG:/9j/4AAQSkZJRgABAQAAAQABAAD',
  'UID:jane-uid',
  'REV:2026-01-01T00:00:00Z',
  'END:VCARD',
]);

/** A company card with no person name. */
export const acme = crlf([
  'BEGIN:VCARD',
  'VERSION:3.0',
  'N:;;;;',
  'ORG:Acme Ltd;',
  'X-ABShowAs:COMPANY',
  'TEL;type=WORK:0800 123 456',
  'UID:acme-uid',
  'END:VCARD',
]);

export const bob = crlf([
  'BEGIN:VCARD',
  'VERSION:3.0',
  'N:Builder;Bob;;;',
  'FN:Bob Builder',
  'EMAIL;type=INTERNET;type=HOME:bob@example.org',
  'BDAY:1604-03-15',
  'UID:bob-uid',
  'END:VCARD',
]);

/** iCloud stores contact groups as vCards too. */
export const group = crlf([
  'BEGIN:VCARD',
  'VERSION:3.0',
  'N:Acme Team',
  'FN:Acme Team',
  'X-ADDRESSBOOKSERVER-KIND:group',
  'X-ADDRESSBOOKSERVER-MEMBER:urn:uuid:jane-uid',
  'UID:group-uid',
  'END:VCARD',
]);
