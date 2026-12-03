import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import type { MessageStructureObject } from 'imapflow';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ToolContext } from '../../src/mcp/context.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { createMailTools } from '../../src/tools/mail/index.js';
import type { ImapConnector } from '../../src/tools/mail/session.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';
import { makePdf, PNG } from '../attachment/samples.js';
import { createFakeSession, message, type FakeMailbox } from './fakeSession.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';

/** text body, then a PNG, a PDF labelled octet-stream, a Latin-1 CSV and a HEIC photo. */
const structure: MessageStructureObject = {
  type: 'multipart/mixed',
  childNodes: [
    { part: '1', type: 'text/plain', parameters: { charset: 'utf-8' }, size: 10 },
    {
      part: '2',
      type: 'image/png',
      disposition: 'attachment',
      dispositionParameters: { filename: 'chart.png' },
      size: 120,
    },
    {
      part: '3',
      type: 'application/octet-stream',
      disposition: 'attachment',
      dispositionParameters: { filename: 'invoice.pdf' },
      size: 900,
    },
    {
      part: '4',
      type: 'text/csv',
      parameters: { charset: 'iso-8859-1', name: 'menu.csv' },
      disposition: 'attachment',
      size: 20,
    },
    {
      part: '5',
      type: 'image/heic',
      disposition: 'attachment',
      dispositionParameters: { filename: 'IMG_0001.HEIC' },
      size: 300,
    },
    {
      part: '6',
      type: 'video/mp4',
      disposition: 'attachment',
      dispositionParameters: { filename: 'huge.mp4' },
      size: 40 * 1024 * 1024,
    },
  ],
};

const inbox = (): FakeMailbox => ({
  messages: [message(7, { bodyStructure: structure })],
  parts: {
    '7:1': 'Body text',
    '7:2': PNG,
    '7:3': makePdf('Invoice 42'),
    '7:4': Buffer.from('dish,price\nCafé,3', 'latin1'),
    '7:5': Buffer.from('heic bytes'),
  },
  charsets: { '7:4': 'iso-8859-1' },
});

async function connect(connector: ImapConnector) {
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const context: ToolContext = {
    credentials: new AppleCredentials('me@icloud.com', PASSWORD),
    logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
    reportAuthFailure,
    confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
  };
  const server = createMcpServer(context, [createMailTools(connector)]);
  const client = new Client({ name: 'test', version: '0.0.0' });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const read = async (args: Record<string, unknown>) =>
    (await client.callTool({ name: 'mail_read_attachment', arguments: args })) as {
      isError?: boolean;
      content: { type: string; text?: string; data?: string; mimeType?: string }[];
    };
  return { client, read, lines, reportAuthFailure };
}

function fake() {
  const fakeSession = createFakeSession({ INBOX: inbox() });
  return {
    ...fakeSession,
    connector: vi.fn<ImapConnector>(() => Promise.resolve(fakeSession.session)),
  };
}

describe('mail_read_attachment', () => {
  it('is registered read-only with bounded inputs', async () => {
    const { client } = await connect(vi.fn());
    const { tools } = await client.listTools();
    const tool = tools.find((t) => t.name === 'mail_read_attachment');
    expect(tool?.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
    expect(tool?.inputSchema.required).toEqual(['folder', 'uid', 'part']);
    expect(tool?.inputSchema.properties).not.toHaveProperty('confirmToken');
  });

  it('returns an image attachment as image content, read-only', async () => {
    const { session, opens, writes, connector } = fake();
    const { read } = await connect(connector);

    const result = await read({ folder: 'INBOX', uid: 7, part: '2' });

    expect(result.isError).toBeFalsy();
    expect(JSON.parse(result.content[0]?.text ?? '')).toEqual({
      folder: 'INBOX',
      uid: 7,
      part: '2',
      filename: 'chart.png',
      mimeType: 'image/png',
      size: PNG.length,
      format: 'image',
    });
    expect(result.content[1]).toEqual({
      type: 'image',
      data: PNG.toString('base64'),
      mimeType: 'image/png',
    });
    expect(opens).toEqual([{ path: 'INBOX', readOnly: true, released: true }]);
    expect(writes).toEqual([]);
    expect(session.download).toHaveBeenCalledWith('7', '2', expect.objectContaining({ uid: true }));
    expect(session.logout).toHaveBeenCalledTimes(1);
  });

  it('returns the text of a PDF even when it is labelled octet-stream', async () => {
    const { connector } = fake();
    const { read } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 7, part: '3' });
    expect(JSON.parse(result.content[0]?.text ?? '')).toMatchObject({
      filename: 'invoice.pdf',
      mimeType: 'application/pdf',
      format: 'pdf-text',
      pages: 1,
    });
    expect(result.content[1]?.text).toBe('--- Page 1 ---\nInvoice 42');
  });

  it('decodes a text attachment in its own charset', async () => {
    const { session, connector } = fake();
    const { read } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 7, part: '4' });
    expect(result.content[1]?.text).toBe('dish,price\nCafé,3');
    expect(session.download).toHaveBeenCalledWith(
      '7',
      '4',
      expect.objectContaining({ decodeText: false }),
    );
  });

  it('explains unsupported types', async () => {
    const { connector } = fake();
    const { read } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 7, part: '5' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/IMG_0001.HEIC.*can't be shown yet/);
  });

  it('refuses an attachment over the limit without downloading it', async () => {
    const { session, connector } = fake();
    const { read } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 7, part: '6' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/over the 10.0 MB limit/);
    expect(session.download).not.toHaveBeenCalled();
  });

  it('only reads parts that are attachments', async () => {
    const { session, connector } = fake();
    const { read } = await connect(connector);
    for (const part of ['1', '9']) {
      const result = await read({ folder: 'INBOX', uid: 7, part });
      expect(result.isError).toBe(true);
      expect(result.content[0]?.text).toMatch(/no attachment with part .*mail_get_attachments/);
    }
    expect(session.download).not.toHaveBeenCalled();
  });

  it('explains an unknown message', async () => {
    const { connector } = fake();
    const { read } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 99, part: '2' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toBe('No message with UID 99 in "INBOX"');
  });

  it('validates the part number before touching iCloud', async () => {
    const connector = vi.fn<ImapConnector>();
    const { read } = await connect(connector);
    for (const part of ['', 'TEXT', '1.', '2.HEADER', '../1']) {
      const result = await read({ folder: 'INBOX', uid: 7, part });
      expect(result.isError).toBe(true);
    }
    expect(connector).not.toHaveBeenCalled();
  });

  it('reports rejected credentials without leaking them', async () => {
    const connector = vi.fn<ImapConnector>(() =>
      Promise.reject(
        Object.assign(new Error('Authentication failed'), { authenticationFailed: true }),
      ),
    );
    const { read, lines, reportAuthFailure } = await connect(connector);
    const result = await read({ folder: 'INBOX', uid: 7, part: '2' });
    expect(result.isError).toBe(true);
    expect(result.content[0]?.text).toMatch(/rejected the Apple ID/);
    expect(reportAuthFailure).toHaveBeenCalledTimes(1);
    expect(lines.join('\n')).not.toContain(PASSWORD);
    expect(JSON.stringify(result)).not.toContain(PASSWORD);
  });
});
