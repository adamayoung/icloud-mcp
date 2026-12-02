import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ToolContext } from '../../src/mcp/context.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createMailTools } from '../../src/tools/mail/index.js';
import type { ImapConnector, ImapSession } from '../../src/tools/mail/session.js';
import { createLogger } from '../../src/util/logger.js';
import { createFakeSession, message } from './fakeSession.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';

async function connectClient(connect: ImapConnector) {
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const context: ToolContext = {
    credentials: new AppleCredentials('me@icloud.com', PASSWORD),
    logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
    reportAuthFailure,
  };
  const server = createMcpServer(context, [createMailTools(connect)]);
  const client = new Client({ name: 'test', version: '0.0.0' });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  return { client, context, lines, reportAuthFailure };
}

const textOf = (result: Awaited<ReturnType<Client['callTool']>>) =>
  (result.content as { type: string; text: string }[])[0]?.text ?? '';

describe('mail tools', () => {
  it('registers four read-only tools', async () => {
    const { client } = await connectClient(vi.fn());
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name).sort()).toEqual([
      'mail_get_attachments',
      'mail_list_folders',
      'mail_read_message',
      'mail_search_messages',
    ]);
    for (const tool of tools) {
      expect(tool.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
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
      INBOX: { messages: [message(9)], parts: { '9:1': 'Hello Adam' } },
    });
    const { client } = await connectClient(() => Promise.resolve(session));
    const result = await client.callTool({
      name: 'mail_read_message',
      arguments: { folder: 'INBOX', uid: 9 },
    });
    expect(result.structuredContent).toMatchObject({ uid: 9, body: 'Hello Adam' });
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
