import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { z } from 'zod';
import { callRefusalMessage, ToolCallLimiter } from '../src/auth/callLimiter.js';
import { AppleCredentials } from '../src/auth/credentials.js';
import type { ToolContext } from '../src/mcp/context.js';
import { createMcpServer } from '../src/mcp/server.js';
import { jsonResult } from '../src/tools/result.js';
import type { ToolModule } from '../src/tools/types.js';
import { WRITE } from '../src/tools/write.js';
import { createLogger } from '../src/util/logger.js';
import { WriteConfirmer } from '../src/write/confirm.js';

const READ_ONLY = { readOnlyHint: true, destructiveHint: false } as const;
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const PASSWORD = 'abcd-efgh-ijkl-mnop';

function limiter(reads = 3, writes = 1) {
  const clock = { now: 0 };
  const instance = new ToolCallLimiter({
    read: [
      { limit: reads, windowMs: MINUTE },
      { limit: reads * 2, windowMs: HOUR },
    ],
    write: [{ limit: writes, windowMs: MINUTE }],
    now: () => clock.now,
  });
  return { instance, clock };
}

describe('ToolCallLimiter', () => {
  it('allows calls up to the limit, then refuses until the window ends', () => {
    const { instance, clock } = limiter();
    for (let i = 0; i < 3; i++) expect(instance.take('me@icloud.com', 'read')).toBeUndefined();
    clock.now = 20_000;
    expect(instance.take('me@icloud.com', 'read')).toEqual({
      kind: 'read',
      limit: 3,
      windowMs: MINUTE,
      retryAfterMs: 40_000,
    });
    clock.now = MINUTE;
    expect(instance.take('me@icloud.com', 'read')).toBeUndefined();
  });

  it('applies every window, reporting the one that frees up last', () => {
    const { instance, clock } = limiter();
    for (let minute = 0; minute < 2; minute++) {
      clock.now = minute * MINUTE;
      for (let i = 0; i < 3; i++) expect(instance.take('me@icloud.com', 'read')).toBeUndefined();
    }
    clock.now = 2 * MINUTE;
    expect(instance.take('me@icloud.com', 'read')).toMatchObject({
      limit: 6,
      windowMs: HOUR,
      retryAfterMs: HOUR - 2 * MINUTE,
    });
  });

  it("doesn't count refused calls", () => {
    const { instance, clock } = limiter(1);
    instance.take('me@icloud.com', 'read');
    for (let i = 0; i < 5; i++) expect(instance.take('me@icloud.com', 'read')).toBeDefined();
    clock.now = MINUTE;
    // Only 1 counted in the hour window (limit 2), so one more is allowed.
    expect(instance.take('me@icloud.com', 'read')).toBeUndefined();
  });

  it('counts reads and writes separately, per account, ignoring case', () => {
    const { instance } = limiter(3, 1);
    expect(instance.take('me@icloud.com', 'write')).toBeUndefined();
    expect(instance.take(' ME@iCloud.com', 'write')).toMatchObject({ kind: 'write', limit: 1 });
    expect(instance.take('me@icloud.com', 'read')).toBeUndefined();
    expect(instance.take('them@icloud.com', 'write')).toBeUndefined();
  });

  it('explains the refusal without blaming the user', () => {
    const message = callRefusalMessage('mail_trash_message', {
      kind: 'write',
      limit: 30,
      windowMs: MINUTE,
      retryAfterMs: 12_300,
    });
    expect(message).toContain('30 write tool calls per minute');
    expect(message).toContain('nothing was changed');
    expect(message).toContain('13 seconds');
  });
});

describe('createMcpServer with a call limiter', () => {
  async function connect(callLimiter: ToolCallLimiter) {
    const ran: string[] = [];
    const module: ToolModule = {
      name: 'fake',
      register(server) {
        server.registerTool(
          'fake_read',
          { description: 'read', inputSchema: { n: z.number().int() }, annotations: READ_ONLY },
          ({ n }) => {
            ran.push(`read ${n}`);
            return jsonResult({ n });
          },
        );
        server.registerTool('fake_write', { description: 'write', annotations: WRITE }, () => {
          ran.push('write');
          return jsonResult({ ok: true });
        });
      },
    };
    const lines: string[] = [];
    const context: ToolContext = {
      credentials: new AppleCredentials('me@icloud.com', PASSWORD),
      logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
      reportAuthFailure: vi.fn(),
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    };
    const server = createMcpServer(context, [module], { limiter: callLimiter });
    const client = new Client({ name: 'test', version: '0.0.0' });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(b), client.connect(a)]);
    return { client, ran, lines };
  }

  it('refuses a call over the limit with a tool error, without running it', async () => {
    const { instance } = limiter(1, 1);
    const { client, ran, lines } = await connect(instance);

    expect((await client.callTool({ name: 'fake_read', arguments: { n: 1 } })).isError).toBeFalsy();
    const refused = await client.callTool({ name: 'fake_read', arguments: { n: 2 } });
    expect(refused.isError).toBe(true);
    expect((refused.content as { text: string }[])[0]?.text).toMatch(/Rate limit reached/);

    // Writes have their own, separate budget.
    expect((await client.callTool({ name: 'fake_write', arguments: {} })).isError).toBeFalsy();
    expect((await client.callTool({ name: 'fake_write', arguments: {} })).isError).toBe(true);

    expect(ran).toEqual(['read 1', 'write']);
    const logs = lines.join('\n');
    expect(logs).toContain('tool call rate limited');
    expect(logs).not.toContain(PASSWORD);
    expect(logs).not.toContain('me@icloud.com');
  });

  it('shares the budget across requests (a new server per request)', async () => {
    const { instance } = limiter(1, 1);
    const first = await connect(instance);
    await first.client.callTool({ name: 'fake_read', arguments: { n: 1 } });
    const second = await connect(instance);
    const refused = await second.client.callTool({ name: 'fake_read', arguments: { n: 2 } });
    expect(refused.isError).toBe(true);
    expect(second.ran).toEqual([]);
  });

  it("doesn't count calls with invalid arguments", async () => {
    const { instance } = limiter(1, 1);
    const { client, ran } = await connect(instance);
    const invalid = await client.callTool({ name: 'fake_read', arguments: { n: 'x' } });
    expect(invalid.isError).toBe(true);
    expect((await client.callTool({ name: 'fake_read', arguments: { n: 1 } })).isError).toBeFalsy();
    expect(ran).toEqual(['read 1']);
  });
});

describe('read and write budgets for the real tools', () => {
  it('counts every tool without a confirmToken as a read', async () => {
    const context: ToolContext = {
      credentials: new AppleCredentials('me@icloud.com', PASSWORD),
      logger: createLogger({ level: 'silent' }),
      reportAuthFailure: vi.fn(),
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    };
    const server = createMcpServer(context);
    const client = new Client({ name: 'test', version: '0.0.0' });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([server.connect(b), client.connect(a)]);
    const { tools } = await client.listTools();
    expect(tools.length).toBeGreaterThan(20);
    for (const tool of tools) {
      const writes = 'confirmToken' in (tool.inputSchema.properties ?? {});
      expect(tool.annotations?.readOnlyHint === true, tool.name).toBe(!writes);
    }
  });
});
