import { Client, StreamableHTTPClientTransport } from '@modelcontextprotocol/client';
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';
import request from 'supertest';
import { afterEach, describe, expect, it } from 'vitest';
import { z } from 'zod';
import { loadConfig } from '../src/config.js';
import { createApp } from '../src/http/app.js';
import { errorResult, jsonResult } from '../src/tools/result.js';
import type { ToolModule } from '../src/tools/types.js';
import { createLogger } from '../src/util/logger.js';

const MODERN = '2026-07-28';
const APPLE_ID = 'me@icloud.com';
const PASSWORD = 'abcd-efgh-ijkl-mnop';
const basic = (user: string, pass = PASSWORD) =>
  `Basic ${Buffer.from(`${user}:${pass}`).toString('base64')}`;

const tools: ToolModule = {
  name: 'probe',
  register(server, context) {
    server.registerTool(
      'whoami',
      { description: 'Echo the caller', inputSchema: z.object({ delayMs: z.number().default(0) }) },
      async ({ delayMs }) => {
        await new Promise((resolve) => setTimeout(resolve, delayMs));
        return jsonResult({ appleId: context.credentials.appleId });
      },
    );
    server.registerTool('reject', { description: 'iCloud rejects the password' }, () => {
      context.reportAuthFailure();
      return errorResult('rejected');
    });
  },
};

function setup(env: NodeJS.ProcessEnv = {}) {
  const lines: string[] = [];
  const logger = createLogger({ level: 'debug', sink: (line) => lines.push(line) });
  const config = loadConfig({ AUTH_FAILURE_LIMIT: '3', ...env });
  return { app: createApp(config, { logger, toolModules: [tools] }), lines };
}

/** A 2026-07-28 request, as the SDK's client puts it on the wire. */
function modern(method: string, params: Record<string, unknown> = {}) {
  const name = typeof params.name === 'string' ? { 'Mcp-Name': params.name } : {};
  return {
    headers: {
      Accept: 'application/json, text/event-stream',
      Authorization: basic(APPLE_ID),
      'MCP-Protocol-Version': MODERN,
      'Mcp-Method': method,
      ...name,
    } as Record<string, string>,
    body: {
      jsonrpc: '2.0',
      id: 7,
      method,
      params: {
        ...params,
        _meta: {
          'io.modelcontextprotocol/protocolVersion': MODERN,
          'io.modelcontextprotocol/clientInfo': { name: 'test', version: '0.0.0' },
          'io.modelcontextprotocol/clientCapabilities': {},
        },
      },
    },
  };
}

describe('protocol revision 2026-07-28', () => {
  const closers: (() => Promise<unknown>)[] = [];
  afterEach(async () => {
    for (const close of closers.splice(0)) await close();
  });

  /** The SDK's own client against a listening server. */
  async function connect(mode: 'auto' | 'legacy', user = APPLE_ID, listening?: { url: string }) {
    const { url } = listening ?? (await listen());
    const client = new Client(
      { name: 'test', version: '0.0.0' },
      { versionNegotiation: { mode }, listChanged: { tools: { onChanged: () => undefined } } },
    );
    await client.connect(
      new StreamableHTTPClientTransport(new URL(url), {
        requestInit: { headers: { Authorization: basic(user) } },
      }),
    );
    closers.unshift(() => client.close());
    return client;
  }

  async function listen() {
    const server = setup().app.listen(0, '127.0.0.1');
    await once(server, 'listening');
    closers.push(() => new Promise((resolve) => server.close(resolve)));
    return { url: `http://127.0.0.1:${(server.address() as AddressInfo).port}/mcp` };
  }

  it.each([
    ['auto', 'modern'],
    ['legacy', 'legacy'],
  ] as const)('serves the SDK client in %s mode', async (mode, era) => {
    const client = await connect(mode);
    expect(client.getProtocolEra()).toBe(era);
    expect(client.getServerVersion()?.name).toBe('icloud-mcp');
    expect(client.getInstructions()).toContain('never sent');
    expect(client.getServerCapabilities()?.tools).toEqual({ listChanged: false });
    expect((await client.listTools()).tools.map((t) => t.name)).toEqual(['whoami', 'reject']);
    const result = await client.callTool({ name: 'whoami', arguments: {} });
    expect(result.structuredContent).toEqual({ appleId: APPLE_ID });
  });

  it('keeps parallel callers apart', async () => {
    const listening = await listen();
    const users = ['a@icloud.com', 'b@icloud.com'];
    const results = await Promise.all(
      users.map(async (user, i) => {
        const client = await connect('auto', user, listening);
        return client.callTool({ name: 'whoami', arguments: { delayMs: 40 - i * 40 } });
      }),
    );
    expect(results.map((r) => r.structuredContent)).toEqual(users.map((appleId) => ({ appleId })));
  });

  it('answers with plain JSON', async () => {
    const { headers, body } = modern('tools/call', { name: 'whoami', arguments: {} });
    const res = await request(setup().app).post('/mcp').set(headers).send(body);
    expect(res.status).toBe(200);
    expect(res.headers['content-type']).toMatch(/^application\/json/);
    expect(res.body.result.structuredContent).toEqual({ appleId: APPLE_ID });
  });

  it('refuses subscriptions instead of holding a stream open, like any unknown method', async () => {
    const { app } = setup();
    const listenCall = modern('subscriptions/listen', {
      notifications: { toolsListChanged: true },
    });
    const refused = await request(app).post('/mcp').set(listenCall.headers).send(listenCall.body);
    const other = modern('no/such-method');
    const unknown = await request(app).post('/mcp').set(other.headers).send(other.body);
    expect(refused.status).toBe(unknown.status);
    expect(refused.body).toEqual(unknown.body);
    expect(refused.body).toMatchObject({ id: 7, error: { code: -32601 } });
  });

  it('checks credentials first and counts rejected passwords', async () => {
    const { app } = setup();
    const { headers, body } = modern('tools/call', { name: 'reject', arguments: {} });
    const anonymous = { ...headers };
    delete anonymous.Authorization;
    expect((await request(app).post('/mcp').set(anonymous).send(body)).status).toBe(401);
    for (let i = 0; i < 3; i += 1) {
      const res = await request(app).post('/mcp').set(headers).send(body);
      expect(res.body.result.isError).toBe(true);
    }
    expect((await request(app).post('/mcp').set(headers).send(body)).status).toBe(429);
  });

  it('never logs what a refused request said', async () => {
    const { app, lines } = setup();
    const { headers, body } = modern('tools/call', { name: 'body-secret', arguments: {} });
    const res = await request(app)
      .post('/mcp')
      .set({ ...headers, 'Mcp-Name': 'header-secret' })
      .send(body);
    expect(res.status).toBe(400);
    const future = modern('tools/list');
    future.body.params._meta['io.modelcontextprotocol/protocolVersion'] = '2099-body-secret';
    await request(app)
      .post('/mcp')
      .set({ ...future.headers, 'MCP-Protocol-Version': '2099-body-secret' })
      .send(future.body);
    const log = lines.join('\n');
    expect(log).toContain('mcp request error');
    for (const secret of ['body-secret', 'header-secret', PASSWORD, APPLE_ID]) {
      expect(log).not.toContain(secret);
    }
  });
});
