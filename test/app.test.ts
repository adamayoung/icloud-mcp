import request from 'supertest';
import { describe, expect, it, vi } from 'vitest';
import { z } from 'zod';
import { loadConfig } from '../src/config.js';
import { createApp } from '../src/http/app.js';
import { errorResult, jsonResult } from '../src/tools/result.js';
import type { ToolModule } from '../src/tools/types.js';
import { createLogger } from '../src/util/logger.js';

const APPLE_ID = 'me@icloud.com';
const PASSWORD = 'abcd-efgh-ijkl-mnop';
const basic = (user: string, pass: string) =>
  `Basic ${Buffer.from(`${user}:${pass}`).toString('base64')}`;
const AUTH = basic(APPLE_ID, PASSWORD);
const MCP_HEADERS = { Accept: 'application/json, text/event-stream' };

/** Test-only module proving that tool handlers receive the request's credentials. */
const probeTools: ToolModule = {
  name: 'probe',
  register(server, context) {
    server.registerTool(
      'whoami',
      { description: 'Echo the caller Apple ID', annotations: { readOnlyHint: true } },
      () => jsonResult({ appleId: context.credentials.appleId }),
    );
    server.registerTool(
      'stamp',
      {
        description: 'Issue or check a confirm token',
        inputSchema: z.object({ token: z.string().optional() }),
      },
      ({ token }) =>
        jsonResult(
          token === undefined
            ? { ...context.confirmations.issue('stamp', 'h') }
            : { check: context.confirmations.check('stamp', token) },
        ),
    );
    server.registerTool(
      'reject',
      {
        description: 'Simulate iCloud rejecting the password',
        inputSchema: z.object({ n: z.number() }),
      },
      () => {
        context.reportAuthFailure();
        return errorResult('iCloud rejected the credentials');
      },
    );
  },
};

/** A tool that waits for `answer()` before iCloud "rejects" the password. */
function slowTools() {
  const waiting: (() => void)[] = [];
  const module: ToolModule = {
    name: 'slow',
    register(server, context) {
      server.registerTool('slow', { description: 'Wait, then be rejected' }, async () => {
        await new Promise<void>((resolve) => waiting.push(resolve));
        context.reportAuthFailure();
        return { content: [{ type: 'text', text: 'rejected' }], isError: true };
      });
    },
  };
  return { module, waiting, answer: () => waiting.splice(0).forEach((resolve) => resolve()) };
}

function setup(env: NodeJS.ProcessEnv = {}, toolModules: ToolModule[] = [probeTools]) {
  const lines: string[] = [];
  const logger = createLogger({ level: 'debug', sink: (line) => lines.push(line) });
  const app = createApp(loadConfig({ AUTH_FAILURE_LIMIT: '3', ...env }), {
    logger,
    toolModules,
  });
  return { app, lines };
}

const rpc = (method: string, params: Record<string, unknown> = {}, id = 1) => ({
  jsonrpc: '2.0',
  id,
  method,
  params,
});

const initialize = rpc('initialize', {
  protocolVersion: '2025-06-18',
  capabilities: {},
  clientInfo: { name: 'test', version: '0.0.0' },
});

describe('HTTP app', () => {
  it('serves an unauthenticated health check', async () => {
    const { app } = setup();
    const res = await request(app).get('/healthz');
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ status: 'ok' });
  });

  it('challenges requests without credentials', async () => {
    const { app } = setup();
    const res = await request(app).post('/mcp').set(MCP_HEADERS).send(initialize);
    expect(res.status).toBe(401);
    expect(res.headers['www-authenticate']).toMatch(/^Basic realm="icloud-mcp"/);
  });

  it('only allows POST on /mcp', async () => {
    const { app } = setup();
    const res = await request(app).get('/mcp').set('Authorization', AUTH);
    expect(res.status).toBe(405);
    expect(res.headers.allow).toBe('POST');
  });

  it('initializes and lists tools with valid credentials', async () => {
    const { app } = setup();
    const init = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .send(initialize);
    expect(init.status).toBe(200);
    expect(init.body.result.serverInfo.name).toBe('icloud-mcp');
    expect(init.headers['mcp-session-id']).toBeUndefined(); // stateless
    expect(init.headers['content-type']).toMatch(/^application\/json/); // never an SSE stream

    const list = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .send(rpc('tools/list'));
    expect(list.body.result.tools.map((t: { name: string }) => t.name)).toEqual([
      'whoami',
      'stamp',
      'reject',
    ]);
  });

  it('answers tool calls with plain JSON, and unknown tools with a JSON-RPC error', async () => {
    const { app } = setup();
    const call = (name: string, args: Record<string, unknown>) =>
      request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', AUTH)
        .send(rpc('tools/call', { name, arguments: args }));
    const ok = await call('whoami', {});
    expect(ok.headers['content-type']).toMatch(/^application\/json/);
    expect(ok.body.result.isError).toBeUndefined();
    const invalid = await call('reject', { n: 'one' });
    expect(invalid.body.result.isError).toBe(true);
    expect(invalid.body.result.content[0].text).toContain('Input validation error');
    const unknown = await call('nope', {});
    expect(unknown.body.error).toMatchObject({ code: -32602, message: 'Tool nope not found' });
  });

  it('gives tool handlers the credentials of their own request only', async () => {
    const { app } = setup();
    const call = (user: string) =>
      request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', basic(user, PASSWORD))
        .send(rpc('tools/call', { name: 'whoami', arguments: {} }));
    const [a, b] = await Promise.all([call('a@icloud.com'), call('b@icloud.com')]);
    expect(a.body.result.structuredContent).toEqual({ appleId: 'a@icloud.com' });
    expect(b.body.result.structuredContent).toEqual({ appleId: 'b@icloud.com' });
  });

  it("binds write confirm tokens to the caller's Apple ID, across requests", async () => {
    const { app } = setup();
    const stamp = (auth: string, token?: string) =>
      request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', auth)
        .send(
          rpc('tools/call', { name: 'stamp', arguments: token === undefined ? {} : { token } }),
        );
    const issued = await stamp(AUTH);
    const { confirmToken } = (
      issued.body as { result: { structuredContent: { confirmToken: string } } }
    ).result.structuredContent;
    const mine = await stamp(AUTH, confirmToken);
    expect(mine.body).toMatchObject({ result: { structuredContent: { check: { binding: 'h' } } } });
    const theirs = await stamp(basic('other@icloud.com', PASSWORD), confirmToken);
    expect(theirs.body).toMatchObject({ result: { structuredContent: { check: 'invalid' } } });
  });

  it('never writes the password or Authorization header to the log', async () => {
    const { app, lines } = setup();
    await request(app).post('/mcp').set(MCP_HEADERS).set('Authorization', AUTH).send(initialize);
    await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .send(rpc('tools/call', { name: 'reject', arguments: { n: 1 } }));
    const log = lines.join('\n');
    expect(lines.length).toBeGreaterThan(0);
    expect(log).not.toContain(PASSWORD);
    expect(log).not.toContain(AUTH.slice(6));
    expect(log).not.toContain(APPLE_ID);
  });

  it('enforces the Apple ID allowlist', async () => {
    const { app } = setup({ ALLOWED_APPLE_IDS: 'Me@iCloud.com' });
    const ok = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .send(initialize);
    expect(ok.status).toBe(200);
    const denied = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', basic('someone@else.com', PASSWORD))
      .send(initialize);
    expect(denied.status).toBe(403);
  });

  it('rate limits an IP after repeated malformed credentials', async () => {
    const { app } = setup();
    for (let i = 0; i < 3; i += 1) {
      const res = await request(app)
        .post('/mcp')
        .set('Authorization', 'Basic !!!')
        .send(initialize);
      expect(res.status).toBe(401);
    }
    const blocked = await request(app).post('/mcp').set('Authorization', AUTH).send(initialize);
    expect(blocked.status).toBe(429);
    expect(Number(blocked.headers['retry-after'])).toBeGreaterThan(0);
  });

  it('rate limits when tools report iCloud rejected the credentials', async () => {
    const { app } = setup();
    for (let i = 0; i < 3; i += 1) {
      await request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', AUTH)
        .send(rpc('tools/call', { name: 'reject', arguments: { n: i } }));
    }
    const blocked = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .send(initialize);
    expect(blocked.status).toBe(429);
  });

  describe('with requests in flight', () => {
    const callSlow = (app: ReturnType<typeof setup>['app'], password: string) =>
      request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', basic(APPLE_ID, password))
        .send(rpc('tools/call', { name: 'slow', arguments: {} }));

    it('admits no more different passwords than the limit allows', async () => {
      const slow = slowTools();
      const { app } = setup({}, [slow.module]);
      const calls = Array.from({ length: 8 }, (_, i) => callSlow(app, `guess-${i}`).then((r) => r));
      await vi.waitFor(() => expect(slow.waiting).toHaveLength(3));
      // The other five are refused without waiting for iCloud.
      const refused = await Promise.race(calls);
      expect(refused.status).toBe(429);
      expect(refused.headers['retry-after']).toBe('1');
      slow.answer();
      const statuses = (await Promise.all(calls)).map((res) => res.status);
      expect(statuses.filter((status) => status === 200)).toHaveLength(3);
      expect(statuses.filter((status) => status === 429)).toHaveLength(5);
      expect((await callSlow(app, 'guess-9')).status).toBe(429);
    });

    it("doesn't hold back parallel requests with the same credentials", async () => {
      const slow = slowTools();
      const { app } = setup({}, [slow.module]);
      const calls = Array.from({ length: 8 }, () => callSlow(app, PASSWORD).then((r) => r));
      await vi.waitFor(() => expect(slow.waiting).toHaveLength(8));
      slow.answer();
      expect((await Promise.all(calls)).map((res) => res.status)).toEqual(Array(8).fill(200));
    });

    it('keeps counting a tool call after its client hangs up', async () => {
      const slow = slowTools();
      const { app, lines } = setup({ AUTH_FAILURE_LIMIT: '1' }, [slow.module]);
      const abandoned = callSlow(app, 'guess-1');
      abandoned.catch(() => undefined); // sends it; the abort is expected
      await vi.waitFor(() => expect(slow.waiting).toHaveLength(1));
      abandoned.abort();
      // Give the server time to see the connection close.
      await new Promise((resolve) => setTimeout(resolve, 50));
      expect((await callSlow(app, 'guess-2')).status).toBe(429);
      slow.answer();
      await vi.waitFor(() => expect(lines.join('\n')).toContain('upstream auth failure reported'));
    });
  });

  it('honours X-Forwarded-For only from a loopback proxy', async () => {
    const { app } = setup();
    // supertest connects over loopback, so the forwarded address is the rate-limit key.
    for (let i = 0; i < 3; i += 1) {
      await request(app)
        .post('/mcp')
        .set('X-Forwarded-For', '203.0.113.7')
        .set('Authorization', 'Basic !!!')
        .send(initialize);
    }
    const other = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('X-Forwarded-For', '203.0.113.8')
      .set('Authorization', AUTH)
      .send(initialize);
    expect(other.status).toBe(200);
  });

  it('rate limits by client IP behind Azure App Service, ignoring the port', async () => {
    const { app } = setup({ TRUST_PROXY: '1' });
    // App Service's front end appends `ip:port`, with a new port per connection. A spoofed
    // left-hand entry must not change the key either.
    for (let i = 0; i < 3; i += 1) {
      await request(app)
        .post('/mcp')
        .set('X-Forwarded-For', `198.51.100.${i}, 203.0.113.7:${50000 + i}`)
        .set('Authorization', 'Basic !!!')
        .send(initialize);
    }
    const blocked = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('X-Forwarded-For', '203.0.113.7:60000')
      .set('Authorization', AUTH)
      .send(initialize);
    expect(blocked.status).toBe(429);

    const other = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('X-Forwarded-For', '203.0.113.8:60001')
      .set('Authorization', AUTH)
      .send(initialize);
    expect(other.status).toBe(200);
  });

  it('rejects unexpected Host headers when ALLOWED_HOSTS is set', async () => {
    const { app } = setup({ ALLOWED_HOSTS: 'vm.example.ts.net' });
    const bad = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Host', 'evil.example.com')
      .set('Authorization', AUTH)
      .send(initialize);
    expect(bad.status).toBe(403);
    expect(bad.body).toEqual({
      jsonrpc: '2.0',
      error: { code: -32000, message: 'Invalid Host: evil.example.com' },
      id: null,
    });
    const good = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Host', 'vm.example.ts.net')
      .set('Authorization', AUTH)
      .send(initialize);
    expect(good.status).toBe(200);
    const health = await request(app).get('/healthz').set('Host', 'evil.example.com');
    expect(health.status).toBe(200);
  });

  it('returns a JSON-RPC parse error for invalid JSON', async () => {
    const { app } = setup();
    const res = await request(app)
      .post('/mcp')
      .set(MCP_HEADERS)
      .set('Authorization', AUTH)
      .set('Content-Type', 'application/json')
      .send('{not json');
    expect(res.status).toBe(400);
    expect(res.body.error.code).toBe(-32700);
  });
});
