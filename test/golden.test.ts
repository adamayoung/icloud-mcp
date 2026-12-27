import request from 'supertest';
import { describe, expect, it } from 'vitest';
import { loadConfig } from '../src/config.js';
import { createApp } from '../src/http/app.js';
import { createLogger } from '../src/util/logger.js';
import { SERVER_VERSION } from '../src/version.js';

/**
 * What the server tells a client about itself, in both protocols it speaks, stored in
 * `test/fixtures/mcp`. The Swift port has to answer the same, so a change to a tool's name,
 * description or schema shows up as a change to these files. `npx vitest run test/golden.test.ts -u`
 * rewrites them.
 */
const MODERN = '2026-07-28';
const LEGACY = '2025-11-25';
const AUTHORIZATION = `Basic ${Buffer.from('me@icloud.com:abcd-efgh-ijkl-mnop').toString('base64')}`;
const client = { name: 'golden', version: '0.0.0' };

const app = createApp(loadConfig({}), {
  logger: createLogger({ level: 'error', sink: () => undefined }),
});

async function send(method: string, params: object, headers: Record<string, string>) {
  const response = await request(app)
    .post('/mcp')
    .set({
      Accept: 'application/json, text/event-stream',
      Authorization: AUTHORIZATION,
      ...headers,
    })
    .send({ jsonrpc: '2.0', id: 1, method, params });
  expect(response.status).toBe(200);
  const { result } = response.body as { result: unknown };
  expect(result).toBeDefined();
  return result;
}

const legacy = (method: string, params: object = {}) =>
  send(method, params, method === 'initialize' ? {} : { 'MCP-Protocol-Version': LEGACY });

const modern = (method: string) =>
  send(
    method,
    {
      _meta: {
        'io.modelcontextprotocol/protocolVersion': MODERN,
        'io.modelcontextprotocol/clientInfo': client,
        'io.modelcontextprotocol/clientCapabilities': {},
      },
    },
    { 'MCP-Protocol-Version': MODERN, 'Mcp-Method': method },
  );

/** Pretty JSON with the release number left out, so a version bump changes nothing here. */
const stored = (value: unknown) =>
  `${JSON.stringify(
    value,
    (key, item: unknown) => (key === 'version' && item === SERVER_VERSION ? '<version>' : item),
    2,
  )}\n`;

describe('what the server says about itself', () => {
  it.each([
    [
      `initialize.${LEGACY}.json`,
      () => legacy('initialize', { protocolVersion: LEGACY, capabilities: {}, clientInfo: client }),
    ],
    [`tools-list.${LEGACY}.json`, () => legacy('tools/list')],
    [`discover.${MODERN}.json`, () => modern('server/discover')],
    [`tools-list.${MODERN}.json`, () => modern('tools/list')],
  ])('matches %s', async (file, answer) => {
    await expect(stored(await answer())).toMatchFileSnapshot(`fixtures/mcp/${file}`);
  });
});
