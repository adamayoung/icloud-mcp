import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createContactsTools } from '../../src/tools/contacts/index.js';
import { createLogger } from '../../src/util/logger.js';
import { fakeICloud, type Route } from './fakeICloud.js';
import { acme, bob, group, jane } from './fixtures.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const cards = { 'jane.vcf': jane, 'acme.vcf': acme, 'bob.vcf': bob, 'group.vcf': group };

async function connect(routes: Route[] = []) {
  const { fetch, requests } = fakeICloud(cards, routes);
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const server = createMcpServer(
    {
      credentials: new AppleCredentials('me@icloud.com', PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    },
    [createContactsTools({ fetch })],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) => {
    const result = await client.callTool({ name, arguments: args });
    return result as {
      isError?: boolean;
      structuredContent?: Record<string, unknown>;
      content: { type: string; text: string }[];
    };
  };
  return { client, call, requests, lines, reportAuthFailure };
}

const namesOf = (result: { structuredContent?: Record<string, unknown> }) =>
  (result.structuredContent?.contacts as { name: string }[]).map((c) => c.name);

describe('contacts tools', () => {
  it('registers two read-only tools', async () => {
    // Plus contacts_create_contact and contacts_update_contact, tested in write.test.ts.
    const { client } = await connect();
    const tools = (await client.listTools()).tools.filter((t) => t.annotations?.readOnlyHint);
    expect(tools.map((t) => t.name).sort()).toEqual([
      'contacts_get_contact',
      'contacts_search_contacts',
    ]);
    for (const tool of tools) {
      expect(tool.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
    }
  });

  it('searches names, organizations, emails and phones, sorted, without groups', async () => {
    const { call, requests } = await connect();
    const result = await call('contacts_search_contacts', { query: 'acme' });
    expect(result.isError).toBeFalsy();
    expect(namesOf(result)).toEqual(['Acme Ltd', 'Dr Jane Q Doe']);
    expect(result.structuredContent).toMatchObject({ count: 2, truncated: false });
    expect((result.structuredContent?.contacts as unknown[])[1]).toEqual({
      id: 'card/jane.vcf',
      name: 'Dr Jane Q Doe',
      organization: 'Acme Ltd',
      emails: [
        { label: 'other', value: 'jane@example.com', primary: true },
        { label: 'work', value: 'jane.doe@acme.example', primary: false },
      ],
      phones: [
        { label: 'mobile', value: '+44 7700 900123', primary: true },
        { label: 'studio', value: '020 7946 0000', primary: false },
      ],
    });
    expect(new Set(requests.map((r) => r.method))).toEqual(new Set(['PROPFIND', 'REPORT']));

    expect(namesOf(await call('contacts_search_contacts', { query: 'bob@example' }))).toEqual([
      'Bob Builder',
    ]);
    expect(namesOf(await call('contacts_search_contacts', { query: '0800123456' }))).toEqual([
      'Acme Ltd',
    ]);
    expect(namesOf(await call('contacts_search_contacts', { query: 'team' }))).toEqual([]);
  });

  it('applies the limit', async () => {
    const { call } = await connect();
    const result = await call('contacts_search_contacts', { query: 'e', limit: 1 });
    expect(result.structuredContent).toMatchObject({ count: 1, truncated: true });
    expect(namesOf(result)).toHaveLength(1);
  });

  it('gets one contact in full by the id search returned', async () => {
    const { call } = await connect();
    const result = await call('contacts_get_contact', { contactId: 'card/jane.vcf' });
    expect(result.isError).toBeFalsy();
    expect(result.structuredContent?.contact).toMatchObject({
      id: 'card/jane.vcf',
      name: 'Dr Jane Q Doe',
      birthday: '1980-02-29',
      addresses: [{ city: 'London', postalCode: 'N1 1AA' }],
      hasPhoto: true,
    });
    expect(result.content[0]?.text).not.toContain('/9j/4AAQ');
  });

  it('says when a contact does not exist, or is a group', async () => {
    const { call } = await connect();
    for (const contactId of ['card/nobody.vcf', 'card/group.vcf']) {
      const result = await call('contacts_get_contact', { contactId });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toContain(`No contact with id ${contactId}`);
    }
  });

  it.each(['../x.vcf', 'card/../x.vcf', 'card/a/b.vcf', 'nocard', '/card/x.vcf', 'card/..'])(
    'rejects the id %s without leaving the address book home',
    async (contactId) => {
      const { call, requests } = await connect();
      const result = await call('contacts_get_contact', { contactId });
      expect(result.isError).toBe(true);
      expect(requests.every((r) => r.method === 'PROPFIND')).toBe(true);
    },
  );

  it('validates search input', async () => {
    const { call } = await connect();
    for (const args of [
      {},
      { query: '   ' },
      { query: 'x'.repeat(201) },
      { query: 'a', limit: 0 },
    ]) {
      expect((await call('contacts_search_contacts', args)).isError).toBe(true);
    }
  });

  it('reports rejected credentials to the rate limiter without leaking them', async () => {
    const { call, reportAuthFailure, lines } = await connect([
      () => new Response('', { status: 401 }),
    ]);
    const result = await call('contacts_search_contacts', { query: 'jane' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/rejected the Apple ID or app-specific password/);
    expect(reportAuthFailure).toHaveBeenCalledOnce();
    const everything = JSON.stringify(result) + lines.join('\n');
    expect(everything).not.toContain(PASSWORD);
    expect(everything).not.toContain('me@icloud.com');
  });

  it('turns an unreachable iCloud into a tool error', async () => {
    const { call, reportAuthFailure } = await connect([() => new Response('', { status: 503 })]);
    const result = await call('contacts_get_contact', { contactId: 'card/jane.vcf' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toContain('HTTP 503');
    expect(reportAuthFailure).not.toHaveBeenCalled();
  });
});
