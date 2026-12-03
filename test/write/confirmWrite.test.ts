import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { z } from 'zod';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ToolContext } from '../../src/mcp/context.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { errorResult, jsonResult } from '../../src/tools/result.js';
import type { ToolModule } from '../../src/tools/types.js';
import {
  confirmToken,
  confirmWrite,
  DESTRUCTIVE_WRITE,
  WRITE,
  writeErrorResult,
} from '../../src/tools/write.js';
import { createLogger } from '../../src/util/logger.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';

/** A pretend upstream: a note whose text can be renamed. */
function fakeNotes() {
  const notes = new Map<number, string>([[1, 'hello']]);
  const commits: { id: number; text: string }[] = [];
  const module: ToolModule = {
    name: 'notes',
    register(server, context) {
      server.registerTool(
        'notes_rename_note',
        {
          description: 'Rename a note',
          inputSchema: { id: z.number().int(), text: z.string(), confirmToken },
          annotations: WRITE,
        },
        async ({ confirmToken: token, ...args }) => {
          try {
            return jsonResult(
              await confirmWrite(context, {
                tool: 'notes_rename_note',
                args,
                confirmToken: token,
                preview: () => {
                  const current = notes.get(args.id);
                  if (current === undefined) throw new Error('no such note');
                  return Promise.resolve({ id: args.id, from: current, to: args.text });
                },
                commit: (preview) => {
                  if (args.text === 'boom') return Promise.reject(new Error('upstream failed'));
                  notes.set(args.id, args.text);
                  commits.push({ id: args.id, text: args.text });
                  return Promise.resolve({ renamed: preview });
                },
                audit: (preview, result) => ({
                  id: preview.id,
                  label: `${preview.to}\nsecond line ${'x'.repeat(200)}`,
                  committed: result !== undefined,
                }),
              }),
            );
          } catch (error) {
            return writeErrorResult(error) ?? errorResult('failed');
          }
        },
      );
    },
  };
  return { notes, commits, module };
}

async function connect(
  module: ToolModule,
  confirmer = new WriteConfirmer(),
  appleId = 'me@icloud.com',
) {
  const lines: string[] = [];
  const context: ToolContext = {
    credentials: new AppleCredentials(appleId, PASSWORD),
    logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
    reportAuthFailure: vi.fn(),
    confirmations: confirmer.forAccount(appleId),
    client: { auth: 'oauth', id: 'client-fp', name: 'Claude' },
  };
  const server = createMcpServer(context, [module]);
  const client = new Client({ name: 'test', version: '0.0.0' });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(b), client.connect(a)]);
  const call = async (args: Record<string, unknown>) => {
    const result = await client.callTool({ name: 'notes_rename_note', arguments: args });
    return {
      result,
      data: result.structuredContent as Record<string, unknown> | undefined,
      text: (result.content as { text: string }[])[0]?.text ?? '',
    };
  };
  return { call, lines };
}

describe('confirmWrite', () => {
  it('previews without changing anything, then commits with the token', async () => {
    const { notes, commits, module } = fakeNotes();
    const { call, lines } = await connect(module);

    const first = await call({ id: 1, text: 'bye' });
    expect(first.data).toMatchObject({
      status: 'preview',
      preview: { id: 1, from: 'hello', to: 'bye' },
      confirmToken: expect.any(String) as unknown,
      expiresAt: expect.any(String) as unknown,
    });
    expect(notes.get(1)).toBe('hello');
    expect(commits).toEqual([]);

    // Same arguments, keys in another order.
    const second = await call({ text: 'bye', id: 1, confirmToken: first.data?.confirmToken });
    expect(second.data).toMatchObject({
      status: 'done',
      renamed: { from: 'hello', to: 'bye' },
    });
    expect(notes.get(1)).toBe('bye');
    expect(commits).toHaveLength(1);
    expect(lines.join('\n')).not.toContain(PASSWORD);
  });

  it('logs one audit line per committed write, none for previews', async () => {
    const { module } = fakeNotes();
    const { call, lines } = await connect(module);
    const audits = () =>
      lines
        .map((line) => JSON.parse(line) as Record<string, unknown>)
        .filter((l) => l.msg === 'audit');

    const { data } = await call({ id: 1, text: 'bye' });
    expect(audits()).toEqual([]);
    await call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });

    const [entry, ...rest] = audits();
    expect(rest).toEqual([]);
    expect(entry).toMatchObject({
      level: 'info',
      audit: 'write',
      tool: 'notes_rename_note',
      outcome: 'done',
      client: { auth: 'oauth', id: 'client-fp', name: 'Claude' },
      target: { id: 1, committed: true },
    });
    const label = (entry?.target as { label: string }).label;
    expect(label).toMatch(/^bye second line x+…$/);
    expect(label).toHaveLength(120);
    const raw = lines.join('\n');
    expect(raw).not.toContain(PASSWORD);
    expect(raw).not.toContain('me@icloud.com');
    expect(raw).not.toContain(String(data?.confirmToken));
  });

  it('logs a failed commit as outcome failed', async () => {
    const { commits, module } = fakeNotes();
    const { call, lines } = await connect(module);
    const { data } = await call({ id: 1, text: 'boom' });
    const result = await call({ id: 1, text: 'boom', confirmToken: data?.confirmToken });
    expect(result.result.isError).toBe(true);
    expect(commits).toEqual([]);
    const audit = lines
      .map((l) => JSON.parse(l) as Record<string, unknown>)
      .find((l) => l.msg === 'audit');
    expect(audit).toMatchObject({ outcome: 'failed', target: { id: 1, committed: false } });
  });

  it('works once per token', async () => {
    const { commits, module } = fakeNotes();
    const { call } = await connect(module);
    const { data } = await call({ id: 1, text: 'bye' });
    await call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });
    // The preview has changed now (from: 'bye'), so a replay gets a fresh preview, not a write.
    const replay = await call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });
    expect(replay.data?.status).toBe('changed');
    expect(commits).toHaveLength(1);
  });

  it('refuses a replay of a token whose preview still matches', async () => {
    const { commits, module } = fakeNotes();
    const confirmer = new WriteConfirmer();
    const { call } = await connect(module, confirmer);
    const { data } = await call({ id: 1, text: 'hello' });
    await call({ id: 1, text: 'hello', confirmToken: data?.confirmToken });
    const replay = await call({ id: 1, text: 'hello', confirmToken: data?.confirmToken });
    expect(replay.result.isError).toBe(true);
    expect(replay.text).toMatch(/already been used/);
    expect(commits).toHaveLength(1);
  });

  it('does not commit different arguments with a token from another preview', async () => {
    const { notes, commits, module } = fakeNotes();
    const { call } = await connect(module);
    const { data } = await call({ id: 1, text: 'bye' });
    const swapped = await call({ id: 1, text: 'evil', confirmToken: data?.confirmToken });
    expect(swapped.data).toMatchObject({
      status: 'changed',
      preview: { to: 'evil' },
      confirmToken: expect.any(String) as unknown,
    });
    expect(swapped.data?.confirmToken).not.toBe(data?.confirmToken);
    expect(notes.get(1)).toBe('hello');
    expect(commits).toEqual([]);
  });

  it('does not commit when the item changed after the preview', async () => {
    const { notes, commits, module } = fakeNotes();
    const { call } = await connect(module);
    const { data } = await call({ id: 1, text: 'bye' });
    notes.set(1, 'edited elsewhere');
    const result = await call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });
    expect(result.data).toMatchObject({ status: 'changed', preview: { from: 'edited elsewhere' } });
    expect(commits).toEqual([]);
  });

  it("refuses another account's token", async () => {
    const { commits, module } = fakeNotes();
    const confirmer = new WriteConfirmer();
    const mine = await connect(module, confirmer, 'me@icloud.com');
    const theirs = await connect(module, confirmer, 'them@icloud.com');
    const { data } = await mine.call({ id: 1, text: 'bye' });
    const result = await theirs.call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });
    expect(result.result.isError).toBe(true);
    expect(result.text).toMatch(/not valid/);
    expect(commits).toEqual([]);
  });

  it('refuses an expired token', async () => {
    const { commits, module } = fakeNotes();
    const clock = { now: 0 };
    const { call } = await connect(module, new WriteConfirmer({ now: () => clock.now }));
    const { data } = await call({ id: 1, text: 'bye' });
    clock.now += 10 * 60 * 1000;
    const result = await call({ id: 1, text: 'bye', confirmToken: data?.confirmToken });
    expect(result.result.isError).toBe(true);
    expect(result.text).toMatch(/expired/);
    expect(commits).toEqual([]);
  });

  it('refuses a forged token', async () => {
    const { commits, module } = fakeNotes();
    const { call } = await connect(module);
    const result = await call({ id: 1, text: 'bye', confirmToken: 'forged' });
    expect(result.result.isError).toBe(true);
    expect(commits).toEqual([]);
  });

  it('exports annotations that say the tools write', () => {
    expect(WRITE).toMatchObject({ readOnlyHint: false, destructiveHint: false });
    expect(DESTRUCTIVE_WRITE).toMatchObject({ readOnlyHint: false, destructiveHint: true });
  });
});
