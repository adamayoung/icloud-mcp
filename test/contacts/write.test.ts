import { Client, InMemoryTransport } from '@modelcontextprotocol/client';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createContactsTools } from '../../src/tools/contacts/index.js';
import { parseVCard } from '../../src/tools/contacts/vcard.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';
import { fakeICloud, type Route } from './fakeICloud.js';
import { acme, bob, group, jane } from './fixtures.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const APPLE_ID = 'me@icloud.com';

interface Result {
  isError?: boolean;
  structuredContent?: Record<string, unknown>;
  content: { type: string; text: string }[];
}

async function connect(
  options: { routes?: Route[]; confirmer?: WriteConfirmer; appleId?: string } = {},
) {
  const icloud = fakeICloud(
    { 'jane.vcf': jane, 'acme.vcf': acme, 'bob.vcf': bob, 'group.vcf': group },
    options.routes,
  );
  const appleId = options.appleId ?? APPLE_ID;
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const server = createMcpServer(
    {
      credentials: new AppleCredentials(appleId, PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: (options.confirmer ?? new WriteConfirmer()).forAccount(appleId),
    },
    [createContactsTools({ fetch: icloud.fetch })],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) =>
    (await client.callTool({ name, arguments: args })) as Result;
  const puts = () => icloud.requests.filter((r) => r.method === 'PUT');
  return { ...icloud, client, call, lines, reportAuthFailure, puts };
}

const tokenOf = (result: Result) => result.structuredContent?.confirmToken as string;

describe('contacts write tools', () => {
  it('registers create as a write and update as a destructive write', async () => {
    const { client } = await connect();
    const { tools } = await client.listTools();
    const byName = new Map(tools.map((t) => [t.name, t]));
    expect(byName.get('contacts_create_contact')?.annotations).toMatchObject({
      readOnlyHint: false,
      destructiveHint: false,
    });
    expect(byName.get('contacts_update_contact')?.annotations).toMatchObject({
      readOnlyHint: false,
      destructiveHint: true,
    });
    for (const name of ['contacts_create_contact', 'contacts_update_contact']) {
      expect(byName.get(name)?.inputSchema.properties).toHaveProperty('confirmToken');
    }
  });

  describe('contacts_create_contact', () => {
    const args = {
      given: 'Sam',
      family: 'Smith',
      organization: 'Widgets, Inc',
      emails: [
        { label: 'work', value: 'sam@widgets.example', primary: true },
        { label: 'Gym', value: 'sam@gym.example' },
      ],
      phones: [{ label: 'mobile', value: '+44 7700 900999' }],
      addresses: [{ label: 'home', street: '2 Low Rd\nFlat 3', city: 'Leeds', postalCode: 'LS1' }],
      urls: [{ label: 'homepage', value: 'https://sam.example/' }],
      birthday: '--07-04',
      note: 'Line one\nLine two',
    };

    it('previews without writing, then saves once with the token', async () => {
      const { call, puts, cards } = await connect();
      const preview = await call('contacts_create_contact', args);
      expect(preview.isError).toBeFalsy();
      expect(preview.structuredContent).toMatchObject({
        status: 'preview',
        preview: {
          action: 'create contact',
          addressBookId: 'card',
          contact: {
            name: 'Sam Smith',
            organization: 'Widgets, Inc',
            emails: [
              { label: 'work', value: 'sam@widgets.example', primary: true },
              { label: 'gym', value: 'sam@gym.example', primary: false },
            ],
            phones: [{ label: 'mobile', value: '+44 7700 900999', primary: false }],
            addresses: [{ label: 'home', street: '2 Low Rd\nFlat 3', city: 'Leeds' }],
            urls: [{ label: 'homepage', value: 'https://sam.example/' }],
            birthday: '--07-04',
            note: 'Line one\nLine two',
          },
          possibleDuplicates: [],
        },
      });
      expect(puts()).toHaveLength(0);

      const done = await call('contacts_create_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      expect(done.isError).toBeFalsy();
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        contact: { name: 'Sam Smith' },
      });
      const contactId = done.structuredContent?.contactId as string;
      expect(contactId).toMatch(/^card\/[0-9A-F-]{36}\.vcf$/);
      expect(puts()).toHaveLength(1);
      expect(puts()[0]?.headers['if-none-match']).toBe('*');
      expect(puts()[0]?.headers['content-type']).toMatch(/^text\/vcard/);

      const stored = cards[contactId.slice('card/'.length)]!;
      expect(stored).toContain('item1.X-ABLabel:Gym');
      expect(stored).toMatch(/\r\nUID:[0-9A-F-]{36}\r\n/);
      expect(stored).toMatch(/\r\nREV:\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\r\n/);
      expect(parseVCard(stored, contactId)?.contact).toMatchObject({ name: 'Sam Smith' });

      // The contact is now readable through the read tools.
      const got = await call('contacts_get_contact', { contactId });
      expect(got.structuredContent?.contact).toMatchObject({ birthday: '--07-04' });

      const again = await call('contacts_create_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      // The preview has moved on (the new card is now a possible duplicate), so no second card.
      expect(again.structuredContent).toMatchObject({
        status: 'changed',
        preview: { possibleDuplicates: [{ id: contactId, name: 'Sam Smith' }] },
      });
      expect(puts()).toHaveLength(1);
    });

    it('audits the saved contact by name and id, without its details', async () => {
      const { call, lines } = await connect();
      const preview = await call('contacts_create_contact', args);
      await call('contacts_create_contact', { ...args, confirmToken: tokenOf(preview) });
      const audit = lines
        .map((line) => JSON.parse(line) as Record<string, unknown>)
        .find((line) => line.msg === 'audit');
      expect(audit).toMatchObject({
        tool: 'contacts_create_contact',
        outcome: 'done',
        target: { name: 'Sam Smith', addressBookId: 'card' },
      });
      expect((audit as { target: { contactId: string } }).target.contactId).toMatch(/^card\//);
      const logs = lines.join('\n');
      expect(logs).not.toContain('sam@widgets.example');
      expect(logs).not.toContain('7700');
      expect(logs).not.toContain('Line one');
    });

    it('uses a token once', async () => {
      const { call, puts } = await connect({
        // A PUT that "succeeds" without storing, so the second preview matches the first.
        routes: [(req) => (req.method === 'PUT' ? new Response(null, { status: 201 }) : undefined)],
      });
      const preview = await call('contacts_create_contact', { given: 'Ann' });
      const token = tokenOf(preview);
      expect(
        (await call('contacts_create_contact', { given: 'Ann', confirmToken: token }))
          .structuredContent,
      ).toMatchObject({ status: 'done' });
      const again = await call('contacts_create_contact', { given: 'Ann', confirmToken: token });
      expect(again.isError).toBe(true);
      expect(again.content[0]?.text).toMatch(/already been used/);
      expect(puts()).toHaveLength(1);
    });

    it('lists contacts it might duplicate', async () => {
      const { call } = await connect();
      const preview = await call('contacts_create_contact', {
        given: 'Robert',
        emails: [{ value: 'BOB@example.org' }],
        phones: [{ value: '0800 123456' }],
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        possibleDuplicates: [
          { id: 'card/acme.vcf', name: 'Acme Ltd' },
          { id: 'card/bob.vcf', name: 'Bob Builder' },
        ],
      });
    });

    it('spots the same phone number written with a country code', async () => {
      const { call } = await connect();
      const preview = await call('contacts_create_contact', {
        given: 'Someone',
        phones: [{ value: '+44 800 123456' }],
      });
      expect(preview.structuredContent?.preview).toMatchObject({
        possibleDuplicates: [{ id: 'card/acme.vcf', name: 'Acme Ltd' }],
      });
    });

    it('marks a card with only an organization as a company', async () => {
      const { call, cards } = await connect();
      const preview = await call('contacts_create_contact', { organization: 'Globex' });
      expect(preview.structuredContent?.preview).toMatchObject({ contact: { name: 'Globex' } });
      const done = await call('contacts_create_contact', {
        organization: 'Globex',
        confirmToken: tokenOf(preview),
      });
      const stored = cards[(done.structuredContent?.contactId as string).slice(5)]!;
      expect(stored).toContain('X-ABShowAs:COMPANY');
      expect(stored).toContain('N:;;;;');
    });

    it('needs a name or an organization', async () => {
      const { call, puts } = await connect();
      const result = await call('contacts_create_contact', { emails: [{ value: 'a@b.example' }] });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toMatch(/name or an organization/);
      expect(puts()).toHaveLength(0);
    });

    it('refuses a token issued for other arguments, another tool or another Apple ID', async () => {
      const confirmer = new WriteConfirmer();
      const { call, puts } = await connect({ confirmer });
      const token = tokenOf(await call('contacts_create_contact', { given: 'Ann' }));

      const otherArgs = await call('contacts_create_contact', {
        given: 'Anne',
        confirmToken: token,
      });
      expect(otherArgs.structuredContent).toMatchObject({ status: 'changed' });

      const otherTool = await call('contacts_update_contact', {
        contactId: 'card/bob.vcf',
        given: 'Ann',
        confirmToken: token,
      });
      expect(otherTool.isError).toBe(true);
      expect(otherTool.content[0]?.text).toMatch(/not valid/);

      const other = await connect({ confirmer, appleId: 'someone@icloud.com' });
      const otherAccount = await other.call('contacts_create_contact', {
        given: 'Ann',
        confirmToken: token,
      });
      expect(otherAccount.isError).toBe(true);
      expect(otherAccount.content[0]?.text).toMatch(/not valid/);
      expect(puts()).toHaveLength(0);
      expect(other.puts()).toHaveLength(0);
    });
  });

  describe('contacts_update_contact', () => {
    it('previews field changes, then saves with If-Match, keeping everything else', async () => {
      const { call, puts, cards } = await connect();
      const args = {
        contactId: 'card/jane.vcf',
        given: 'Janet',
        jobTitle: 'CTO',
        nickname: null,
        phones: [
          { label: 'mobile', value: '+44 7700 900123', primary: true },
          { label: 'Studio', value: '020 7946 0000' },
          { label: 'work', value: '020 7946 1111' },
        ],
      };
      const preview = await call('contacts_update_contact', args);
      expect(preview.isError).toBeFalsy();
      expect(preview.structuredContent).toMatchObject({
        status: 'preview',
        preview: {
          action: 'update contact',
          contactId: 'card/jane.vcf',
          name: 'Dr Jane Q Doe',
          version: '"etag-1"',
          changes: {
            name: { from: 'Dr Jane Q Doe', to: 'Dr Janet Q Doe' },
            jobTitle: { from: 'Chief Scientist', to: 'CTO' },
            nickname: { from: 'JD', to: null },
            phones: {
              to: [
                { label: 'mobile', value: '+44 7700 900123', primary: true },
                { label: 'studio', value: '020 7946 0000', primary: false },
                { label: 'work', value: '020 7946 1111', primary: false },
              ],
            },
          },
        },
      });
      const changes = (preview.structuredContent?.preview as { changes: object }).changes;
      expect(Object.keys(changes).sort()).toEqual([
        'jobTitle',
        'name',
        'nickname',
        'phones',
        'structuredName',
      ]);
      expect(puts()).toHaveLength(0);
      expect(cards['jane.vcf']).toBe(jane);

      const done = await call('contacts_update_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      expect(done.isError).toBeFalsy();
      expect(done.structuredContent).toMatchObject({
        status: 'done',
        contactId: 'card/jane.vcf',
        contact: { name: 'Dr Janet Q Doe', jobTitle: 'CTO', nickname: null },
      });
      expect(puts()).toHaveLength(1);
      expect(puts()[0]?.headers['if-match']).toBe('"etag-1"');
      expect(puts()[0]?.url).toBe('https://p42-contacts.icloud.com/123456/carddav/card/jane.vcf');

      const stored = cards['jane.vcf']!;
      // Untouched properties survive exactly, including ones the server doesn't manage.
      for (const kept of [
        'PRODID:-//Apple Inc.//iPhone OS 18.0//EN',
        'item1.EMAIL;type=INTERNET;type=pref:jane@example.com',
        'item2.TEL:020 7946 0000',
        'item2.X-ABLabel:Studio',
        'item3.X-ABADR:gb',
        'item5.X-ABDATE;type=pref:2010-06-12',
        'item6.X-ABRELATEDNAMES;type=pref:John Doe',
        'PHOTO;ENCODING=b;TYPE=JPEG:/9j/4AAQSkZJRgABAQAAAQABAAD',
        'UID:jane-uid',
        'BDAY;VALUE=date:1980-02-29',
      ]) {
        expect(stored).toContain(`${kept}\r\n`);
      }
      expect(stored).not.toContain('NICKNAME');
      expect(stored).not.toContain('REV:2026-01-01T00:00:00Z');
      expect(stored).toContain('TEL;type=WORK:020 7946 1111');

      const again = await call('contacts_update_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      expect(again.isError).toBe(true);
      expect(puts()).toHaveLength(1);
    });

    it('returns a new preview instead of writing when the card changed after the preview', async () => {
      const { call, puts, etags } = await connect();
      const args = { contactId: 'card/bob.vcf', jobTitle: 'Builder' };
      const preview = await call('contacts_update_contact', args);
      etags['bob.vcf'] = '"edited-on-iphone"';
      const result = await call('contacts_update_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      expect(result.structuredContent).toMatchObject({
        status: 'changed',
        preview: { version: '"edited-on-iphone"' },
      });
      expect(puts()).toHaveLength(0);
    });

    it('saves nothing when iCloud refuses the If-Match', async () => {
      const { call } = await connect({
        routes: [(req) => (req.method === 'PUT' ? new Response('', { status: 412 }) : undefined)],
      });
      const args = { contactId: 'card/bob.vcf', jobTitle: 'Builder' };
      const preview = await call('contacts_update_contact', args);
      const result = await call('contacts_update_contact', {
        ...args,
        confirmToken: tokenOf(preview),
      });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toMatch(/changed in iCloud after the preview/);
    });

    it('refuses groups, unknown contacts and no-op changes', async () => {
      const { call, puts } = await connect();
      for (const contactId of ['card/group.vcf', 'card/nobody.vcf']) {
        const result = await call('contacts_update_contact', { contactId, given: 'X' });
        expect(result.isError).toBe(true);
        expect(result.content[0]?.text).toContain(`No contact with id ${contactId}`);
      }
      const none = await call('contacts_update_contact', { contactId: 'card/bob.vcf' });
      expect(none.content[0]?.text).toMatch(/pass at least one field/);
      const same = await call('contacts_update_contact', {
        contactId: 'card/bob.vcf',
        given: 'Bob',
        emails: [{ label: 'home', value: 'bob@example.org' }],
      });
      expect(same.content[0]?.text).toMatch(/already has those values/);
      expect(puts()).toHaveLength(0);
    });

    it('rejects ids outside the address book home', async () => {
      const { call, requests } = await connect();
      for (const contactId of ['../x.vcf', 'card/../x.vcf', 'card/a/b.vcf', '/card/x.vcf']) {
        const result = await call('contacts_update_contact', { contactId, given: 'X' });
        expect(result.isError).toBe(true);
      }
      expect(requests.every((r) => r.method === 'PROPFIND')).toBe(true);
    });
  });

  it.each([
    { given: 'A;B' },
    { given: 'Line\nbreak' },
    { family: 'x'.repeat(101) },
    { given: 'A', emails: [{ value: 'not an email' }] },
    { given: 'A', phones: [{ value: '123;456' }] },
    { given: 'A', urls: [{ value: 'javascript:alert(1)' }] },
    { given: 'A', urls: [{ value: 'https://a.example/x,y' }] },
    { given: 'A', birthday: '2023-02-30' },
    { given: 'A', birthday: '12/05/1990' },
    { given: 'A', emails: [{ label: 'a;b', value: 'a@b.example' }] },
    { given: 'A', note: 'bell\u0007' },
    { given: 'A', emails: Array.from({ length: 21 }, (_, i) => ({ value: `a${i}@b.example` })) },
  ])('rejects invalid input %j without contacting iCloud', async (args) => {
    const { call, requests } = await connect();
    const result = await call('contacts_create_contact', args);
    expect(result.isError).toBe(true);
    expect(requests).toHaveLength(0);
  });

  it('keeps a note from adding vCard properties', async () => {
    const { call, cards } = await connect();
    const args = { given: 'Eve', note: 'hi\r\nEND:VCARD\r\nBEGIN:VCARD\nFN:x' };
    const preview = await call('contacts_create_contact', args);
    const done = await call('contacts_create_contact', { ...args, confirmToken: tokenOf(preview) });
    const stored = cards[(done.structuredContent?.contactId as string).slice(5)]!;
    expect(stored.match(/^(BEGIN|END):VCARD/gm)).toHaveLength(2);
    expect(stored).toContain('NOTE:hi\\nEND:VCARD\\nBEGIN:VCARD\\nFN:x\r\n');
  });

  it('reports rejected credentials to the rate limiter without leaking them', async () => {
    const { call, reportAuthFailure, lines, puts } = await connect({
      routes: [() => new Response('', { status: 401 })],
    });
    const result = await call('contacts_update_contact', {
      contactId: 'card/jane.vcf',
      given: 'X',
    });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/rejected the Apple ID or app-specific password/);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    const everything = JSON.stringify(result) + lines.join('\n');
    expect(everything).not.toContain(PASSWORD);
    expect(everything).not.toContain(APPLE_ID);
    expect(puts()).toHaveLength(0);
  });

  it('reports a 401 on the PUT itself', async () => {
    const { call, reportAuthFailure, lines } = await connect({
      routes: [(req) => (req.method === 'PUT' ? new Response('', { status: 401 }) : undefined)],
    });
    const preview = await call('contacts_create_contact', { given: 'Zed' });
    const result = await call('contacts_create_contact', {
      given: 'Zed',
      confirmToken: tokenOf(preview),
    });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    expect(lines.join('\n')).not.toContain(PASSWORD);
  });
});
