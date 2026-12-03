import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import type { ListResponse } from 'imapflow';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ToolContext } from '../../src/mcp/context.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createMailTools } from '../../src/tools/mail/index.js';
import type { ImapConnector, ImapSession } from '../../src/tools/mail/session.js';
import { createLogger } from '../../src/util/logger.js';
import { createFakeSession, message } from './fakeSession.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';

async function connectClient(connect: ImapConnector) {
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const context: ToolContext = {
    credentials: new AppleCredentials('me@icloud.com', PASSWORD),
    logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
    reportAuthFailure,
    confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
  };
  const server = createMcpServer(context, [createMailTools(connect)]);
  const client = new Client({ name: 'test', version: '0.0.0' });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  return { client, context, lines, reportAuthFailure };
}

const listEntry = (path: string): ListResponse => ({
  path,
  pathAsListed: path,
  name: path,
  delimiter: '/',
  parent: [],
  parentPath: '',
  flags: new Set(),
  listed: true,
  subscribed: true,
});

const textOf = (result: Awaited<ReturnType<Client['callTool']>>) =>
  (result.content as { type: string; text: string }[])[0]?.text ?? '';

describe('mail tools', () => {
  it('registers seven read-only tools', async () => {
    const { client } = await connectClient(vi.fn());
    const { tools } = await client.listTools();
    const reads = tools.filter((t) => t.annotations?.readOnlyHint === true);
    expect(reads.map((t) => t.name).sort()).toEqual([
      'mail_get_attachments',
      'mail_list_folders',
      'mail_list_unread',
      'mail_read_attachment',
      'mail_read_message',
      'mail_search_all_folders',
      'mail_search_messages',
    ]);
    for (const tool of reads) {
      expect(tool.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
      expect(tool.inputSchema.properties).not.toHaveProperty('confirmToken');
    }
  });

  it('connects with the request credentials and logs out afterwards', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [message(1), message(2)] } });
    const connect = vi.fn<ImapConnector>(() => Promise.resolve(session));
    const { client, context } = await connectClient(connect);

    const result = await client.callTool({ name: 'mail_search_messages', arguments: {} });

    expect(result.isError).toBeFalsy();
    expect(connect).toHaveBeenCalledWith(context.credentials);
    expect(session.logout).toHaveBeenCalledTimes(1);
    expect(result.structuredContent).toMatchObject({
      folder: 'INBOX',
      total: 2,
      limit: 25,
      offset: 0,
      nextOffset: null,
    });
  });

  it('reads a message', async () => {
    const { session } = createFakeSession({
      INBOX: { messages: [message(9)], parts: { '9:1': 'Hello Alex' } },
    });
    const { client } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({
      name: 'mail_read_message',
      arguments: { folder: 'INBOX', uid: 9 },
    });
    expect(result.structuredContent).toMatchObject({ uid: 9, body: 'Hello Alex' });
  });

  it('lists attachments', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [message(9)] } });
    const { client } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({
      name: 'mail_get_attachments',
      arguments: { folder: 'INBOX', uid: 9 },
    });
    expect(result.structuredContent).toEqual({ folder: 'INBOX', uid: 9, attachments: [] });
  });

  it('lists unread messages read-only, newest first', async () => {
    const { session, opens } = createFakeSession({
      Work: { messages: [message(1), message(2), message(3)], searchResult: [1, 3] },
    });
    const { client } = await connectClient(() => Promise.resolve(session));

    const result = await client.callTool({
      name: 'mail_list_unread',
      arguments: { folder: 'Work', since: '2026-11-01', limit: 1 },
    });

    expect(result.isError).toBeFalsy();
    expect(session.search).toHaveBeenCalledWith(
      { since: '2026-11-01', seen: false },
      { uid: true },
    );
    expect(result.structuredContent).toMatchObject({
      folder: 'Work',
      total: 2,
      nextOffset: 1,
      messages: [{ uid: 3, seen: false }],
    });
    expect(opens).toEqual([{ path: 'Work', readOnly: true, released: true }]);
  });

  it('lists unread in the inbox by default', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [], searchResult: [] } });
    const { client } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({ name: 'mail_list_unread', arguments: {} });
    expect(result.structuredContent).toMatchObject({ folder: 'INBOX', total: 0, messages: [] });
    expect(session.search).toHaveBeenCalledWith({ seen: false }, { uid: true });
  });

  it.each([{ limit: 0 }, { limit: 101 }, { offset: -1 }, { since: '2026-13-01' }, { folder: '' }])(
    'rejects bad unread arguments %j before touching iCloud',
    async (args) => {
      const connect = vi.fn<ImapConnector>();
      const { client } = await connectClient(connect);
      const result = await client.callTool({ name: 'mail_list_unread', arguments: args });
      expect(result.isError).toBe(true);
      expect(connect).not.toHaveBeenCalled();
    },
  );

  it('reports rejected credentials from mail_list_unread without leaking them', async () => {
    const connect: ImapConnector = () =>
      Promise.reject(
        Object.assign(new Error('Authentication failed'), { authenticationFailed: true }),
      );
    const { client, lines, reportAuthFailure } = await connectClient(connect);
    const result = await client.callTool({ name: 'mail_list_unread', arguments: {} });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    const output = lines.join('\n') + textOf(result);
    expect(output).not.toContain(PASSWORD);
    expect(output).not.toContain('me@icloud.com');
  });

  it('searches all folders and merges the results with their folder', async () => {
    const { session, opens } = createFakeSession(
      {
        INBOX: { messages: [message(1)] },
        Archive: { messages: [message(5)] },
        Junk: { messages: [message(9)] },
      },
      [
        { ...listEntry('INBOX'), status: { path: 'INBOX', messages: 1 } },
        { ...listEntry('Archive'), status: { path: 'Archive', messages: 1 } },
        { ...listEntry('Junk'), specialUse: '\\Junk', status: { path: 'Junk', messages: 1 } },
      ],
    );
    const { client } = await connectClient(() => Promise.resolve(session));

    const result = await client.callTool({
      name: 'mail_search_all_folders',
      arguments: { subject: 'invoice' },
    });

    expect(result.isError).toBeFalsy();
    expect(session.search).toHaveBeenCalledWith({ subject: 'invoice' }, { uid: true });
    expect(result.structuredContent).toMatchObject({
      total: 2,
      complete: true,
      limit: 25,
      messages: [
        { folder: 'Archive', uid: 5 },
        { folder: 'INBOX', uid: 1 },
      ],
    });
    expect(opens.every((o) => o.readOnly === true && o.released)).toBe(true);
    expect(session.logout).toHaveBeenCalledTimes(1);
  });

  it('opens extra connections with the same credentials for a big search, and closes them', async () => {
    const boxes: Record<string, { messages: ReturnType<typeof message>[] }> = {};
    const list: ListResponse[] = [];
    for (let i = 1; i <= 30; i += 1) {
      boxes[`F${i}`] = { messages: [message(i)] };
      list.push({ ...listEntry(`F${i}`), status: { path: `F${i}`, messages: 1 } });
    }
    const sessions: ReturnType<typeof createFakeSession>[] = [];
    const connect = vi.fn<ImapConnector>((credentials) => {
      expect(credentials.appPassword).toBe(PASSWORD);
      // The second extra connection is refused (connection limit): the search carries on.
      if (sessions.length === 2) {
        sessions.push(createFakeSession({}));
        return Promise.reject(new Error('Too many simultaneous connections'));
      }
      const fake = createFakeSession(boxes, list);
      sessions.push(fake);
      return Promise.resolve(fake.session);
    });
    const { client, lines, reportAuthFailure } = await connectClient(connect);

    const result = await client.callTool({ name: 'mail_search_all_folders', arguments: {} });

    expect(result.isError).toBeFalsy();
    expect(connect).toHaveBeenCalledTimes(4);
    expect(result.structuredContent).toMatchObject({ complete: true, foldersSearched: 30 });
    await vi.waitFor(() => {
      for (const [i, fake] of sessions.entries()) {
        if (i !== 2) expect(fake.session.logout).toHaveBeenCalledTimes(1);
      }
    });
    expect(reportAuthFailure).not.toHaveBeenCalled();
    expect(lines.join('\n') + textOf(result)).not.toContain(PASSWORD);
    // The fixture mail is addressed to me@icloud.com, so only the logs are checked for it.
    expect(lines.join('\n')).not.toContain('me@icloud.com');
  });

  it.each([
    { limit: 51 },
    { offset: 1001 },
    { timeBudgetSeconds: 1 },
    { timeBudgetSeconds: 121 },
    { folders: [''] },
    { excludeFolders: Array.from({ length: 201 }, (_, i) => `F${i}`) },
    { before: 'tomorrow' },
  ])('rejects bad all-folder search arguments %j before touching iCloud', async (args) => {
    const connect = vi.fn<ImapConnector>();
    const { client } = await connectClient(connect);
    const result = await client.callTool({ name: 'mail_search_all_folders', arguments: args });
    expect(result.isError).toBe(true);
    expect(connect).not.toHaveBeenCalled();
  });

  it('reports rejected credentials from mail_search_all_folders without leaking them', async () => {
    const connect: ImapConnector = () =>
      Promise.reject(
        Object.assign(new Error('Authentication failed'), { authenticationFailed: true }),
      );
    const { client, lines, reportAuthFailure } = await connectClient(connect);
    const result = await client.callTool({ name: 'mail_search_all_folders', arguments: {} });
    expect(result.isError).toBe(true);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    const output = lines.join('\n') + textOf(result);
    expect(output).not.toContain(PASSWORD);
    expect(output).not.toContain('me@icloud.com');
  });

  it('rejects bad dates before touching iCloud', async () => {
    const connect = vi.fn<ImapConnector>();
    const { client } = await connectClient(connect);
    const result = await client.callTool({
      name: 'mail_search_messages',
      arguments: { since: 'last tuesday' },
    });
    expect(result.isError).toBe(true);
    expect(connect).not.toHaveBeenCalled();
  });

  it('reports rejected credentials to the rate limiter without leaking them', async () => {
    const connect: ImapConnector = () =>
      Promise.reject(
        Object.assign(new Error('Authentication failed'), { authenticationFailed: true }),
      );
    const { client, lines, reportAuthFailure } = await connectClient(connect);

    const result = await client.callTool({ name: 'mail_list_folders', arguments: {} });

    expect(result.isError).toBe(true);
    expect(textOf(result)).toMatch(/rejected the Apple ID or app-specific password/);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    const output = lines.join('\n') + textOf(result);
    expect(output).not.toContain(PASSWORD);
    expect(output).not.toContain('me@icloud.com');
  });

  it('explains an unknown folder', async () => {
    const { session } = createFakeSession({});
    const { client, reportAuthFailure } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({
      name: 'mail_search_messages',
      arguments: { folder: 'Nope' },
    });
    expect(result.isError).toBe(true);
    expect(textOf(result)).toMatch(/folder does not exist/);
    expect(reportAuthFailure).not.toHaveBeenCalled();
    expect(session.logout).toHaveBeenCalled();
  });

  it('explains an unknown message', async () => {
    const { session } = createFakeSession({ INBOX: { messages: [] } });
    const { client } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({
      name: 'mail_read_message',
      arguments: { folder: 'INBOX', uid: 5 },
    });
    expect(result.isError).toBe(true);
    expect(textOf(result)).toBe('No message with UID 5 in "INBOX"');
  });

  it('hides unexpected errors and closes the socket if logout fails', async () => {
    const { session } = createFakeSession({});
    session.list.mockRejectedValueOnce(new Error('socket hang up'));
    session.logout.mockRejectedValueOnce(new Error('already closed'));
    const { client, lines } = await connectClient(() => Promise.resolve(session as ImapSession));

    const result = await client.callTool({ name: 'mail_list_folders', arguments: {} });

    expect(result.isError).toBe(true);
    expect(textOf(result)).toBe('Could not reach iCloud Mail. Try again in a moment.');
    expect(session.close).toHaveBeenCalled();
    expect(lines.some((l) => l.includes('socket hang up'))).toBe(true);
  });
});
