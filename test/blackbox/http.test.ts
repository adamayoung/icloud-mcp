import { createHash } from 'node:crypto';
import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest';
import { fingerprint, TokenSealer } from '../../src/oauth/sealer.js';
import { fixture } from '../fixtures.js';
import { isExpected, itWith } from './areas.js';
import { basic, connect, post } from './client.js';
import { APPLE_ID, FakeICloud, PASSWORD, sampleContents } from './icloud.js';
import { stored } from './normalise.js';
import { ServerUnderTest, TOKEN_KEY } from './server.js';

/**
 * Everything around the tools: protocols, sign-in, tokens, limits and shutdown. Tokens are made and
 * opened here with the TypeScript sealer whichever server is running, which is what shows that
 * people stay signed in when one replaces the other.
 */
const REDIRECT = 'https://claude.ai/api/mcp/auth_callback';
const sealer = new TokenSealer(Buffer.from(TOKEN_KEY, 'base64'));
const credentials = { sub: APPLE_ID, pwd: PASSWORD };
const now = () => Math.floor(Date.now() / 1000);
const icloud = new FakeICloud();
let server: ServerUnderTest;

beforeAll(async () => {
  await icloud.start();
  server = await ServerUnderTest.start(icloud);
}, 40_000);
beforeEach(() => icloud.reset(sampleContents()));
afterAll(async () => {
  await server.stop();
  await icloud.stop();
  expect(server.output).not.toContain(PASSWORD);
  expect(server.output).not.toContain(APPLE_ID);
});

const url = (path: string) => new URL(path, server.url);
const file = (name: string) => `../fixtures/blackbox/${name}.json`;
const listTools = { jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} };
const accessToken = (fields: object = {}) =>
  sealer.seal('access', { cid: 'x', n: 'Claude', exp: now() + 600, ...credentials, ...fields });

describe('what a client is told', () => {
  it('is healthy', async () => {
    const response = await fetch(url('/healthz'));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ status: 'ok', version: expect.any(String) });
  });

  /** The stored answer, with the version this server gives and without the areas it lacks. */
  const golden = (name: string, answer: unknown): unknown => {
    const version = /"version":"([^"]+)"/.exec(JSON.stringify(answer))?.[1] ?? '';
    const told = JSON.parse(fixture(`mcp/${name}.json`).replaceAll('<version>', version)) as Told;
    if (told.tools !== undefined) told.tools = told.tools.filter((tool) => isExpected(tool.name));
    return comparable(told);
  };
  interface Told {
    capabilities?: { tools?: { listChanged?: boolean } };
    tools?: { name: string }[];
  }
  /** Leaving `listChanged` out means the same as false, and the Swift SDK leaves it out. */
  const comparable = (answer: unknown) => {
    const { capabilities } = answer as Told;
    if (capabilities?.tools?.listChanged === false) delete capabilities.tools.listChanged;
    return answer;
  };

  it('describes itself and its tools in 2025-11-25', async () => {
    const start = await post(server.url, {
      jsonrpc: '2.0',
      id: 1,
      method: 'initialize',
      params: {
        protocolVersion: '2025-11-25',
        capabilities: {},
        clientInfo: { name: 'blackbox', version: '0.0.0' },
      },
    });
    expect(start.headers.get('content-type')).toMatch(/^application\/json/);
    expect(start.headers.get('mcp-session-id')).toBeNull();
    const { result } = (await start.json()) as { result: unknown };
    expect(comparable(result)).toEqual(golden('initialize.2025-11-25', result));

    const tools = (await (await post(server.url, listTools)).json()) as { result: unknown };
    expect(tools.result).toEqual(golden('tools-list.2025-11-25', tools.result));
  });

  it('describes itself and its tools in 2026-07-28', async () => {
    const ask = async (method: string) => {
      const response = await post(
        server.url,
        {
          jsonrpc: '2.0',
          id: 1,
          method,
          params: {
            _meta: {
              'io.modelcontextprotocol/protocolVersion': '2026-07-28',
              'io.modelcontextprotocol/clientInfo': { name: 'blackbox', version: '0.0.0' },
              'io.modelcontextprotocol/clientCapabilities': {},
            },
          },
        },
        {
          Authorization: basic(),
          'MCP-Protocol-Version': '2026-07-28',
          'Mcp-Method': method,
        },
      );
      return { status: response.status, body: (await response.json()) as { result: unknown } };
    };
    const discover = await ask('server/discover');
    expect(comparable(discover.body.result)).toEqual(
      golden('discover.2026-07-28', discover.body.result),
    );
    const tools = await ask('tools/list');
    expect(tools.body.result).toEqual(golden('tools-list.2026-07-28', tools.body.result));
    // Nothing is ever announced, so there is nothing to listen to.
    expect(await ask('subscriptions/listen')).toMatchObject({
      status: 404,
      body: { error: { code: -32601 } },
    });
  });

  itWith('account_get_identity').each(['auto', 'legacy'] as const)(
    'serves the SDK client in %s mode',
    async (mode) => {
      const { client, call } = await connect(server.url, basic(), mode);
      expect(client.getProtocolEra()).toBe(mode === 'auto' ? 'modern' : 'legacy');
      expect((await call('account_get_identity')).result).toMatchObject({
        email: 'owner@example.com',
      });
      await client.close();
    },
  );
});

describe('requests it refuses', () => {
  it.each(['GET', 'DELETE'])('has no %s /mcp', async (method) => {
    const response = await fetch(url('/mcp'), { method, headers: { Authorization: basic() } });
    expect(response.status).toBe(405);
    expect(response.headers.get('allow')).toBe('POST');
  });

  it('has nothing at other paths', async () => {
    expect((await fetch(url('/nope'))).status).toBe(404);
  });

  it('answers broken and oversized JSON with an error', async () => {
    const broken = await post(server.url, '{"jsonrpc":');
    expect(broken.status).toBe(400);
    expect(await broken.json()).toMatchObject({ error: { code: -32700 } });
    const big = await post(server.url, { ...listTools, params: { x: 'x'.repeat(1_100_000) } });
    expect(big.status).toBe(413);
  });

  itWith('contacts_search_contacts')(
    'checks arguments against the schema before calling iCloud',
    async () => {
      const { client, call } = await connect(server.url);
      for (const args of [
        {},
        { query: '' },
        { query: 'jane', limit: 0 },
        { query: 'jane', limit: 1.5 },
        { query: 7 },
      ]) {
        expect((await call('contacts_search_contacts', args)).isError, JSON.stringify(args)).toBe(
          true,
        );
      }
      expect(icloud.requests).toEqual([]);
      await client.close();
    },
  );

  it('points a client without credentials at the sign-in metadata', async () => {
    for (const [headers, error] of [
      [{}, ''],
      [{ Authorization: 'Bearer nope' }, 'error="invalid_token", '],
      [{ Authorization: `Bearer ${accessToken({ exp: now() - 1 })}` }, 'error="invalid_token", '],
    ] as [Record<string, string>, string][]) {
      const response = await post(server.url, listTools, headers);
      expect(response.status).toBe(401);
      expect(response.headers.get('www-authenticate')).toBe(
        `Bearer ${error}resource_metadata="${server.url}/.well-known/oauth-protected-resource/mcp"`,
      );
      expect(await response.json()).toMatchObject({ error: { code: -32001 } });
    }
  });
});

describe('sign-in', () => {
  const json = async (response: Response) => ({
    status: response.status,
    body: (await response.json()) as Record<string, unknown>,
  });
  const register = (redirect_uris: string[]) =>
    fetch(url('/register'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        redirect_uris,
        client_name: 'Claude',
        token_endpoint_auth_method: 'none',
      }),
    }).then(json);
  const token = (form: Record<string, string>) =>
    fetch(url('/token'), { method: 'POST', body: new URLSearchParams(form) }).then(json);

  const verifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk';
  const challenge = createHash('sha256').update(verifier).digest('base64url');
  const clientId = sealer.seal('client', { r: [REDIRECT], n: 'Claude', iat: now() });
  const authorize = (extra: Record<string, string> = {}) => {
    const page = url('/authorize');
    page.search = new URLSearchParams({
      response_type: 'code',
      client_id: clientId,
      redirect_uri: REDIRECT,
      code_challenge: challenge,
      code_challenge_method: 'S256',
      state: 'xyz',
      resource: `${server.url}/mcp`,
      ...extra,
    }).toString();
    return fetch(page, { redirect: 'manual' });
  };
  let codes = 0;
  const code = (fields: object = {}) =>
    sealer.seal('code', {
      cid: fingerprint(clientId),
      r: REDIRECT,
      cc: challenge,
      jti: `code-${++codes}`,
      exp: now() + 60,
      ...credentials,
      ...fields,
    });
  const exchange = (sealed: string, extra: Record<string, string> = {}) =>
    token({
      grant_type: 'authorization_code',
      client_id: clientId,
      code: sealed,
      code_verifier: verifier,
      redirect_uri: REDIRECT,
      resource: `${server.url}/mcp`,
      ...extra,
    });

  it('publishes its metadata', async () => {
    const paths = [
      '/.well-known/oauth-protected-resource/mcp',
      '/.well-known/oauth-protected-resource',
      '/.well-known/oauth-authorization-server',
    ];
    const metadata = await Promise.all(
      paths.map(async (path) => [path, (await json(await fetch(url(path)))).body]),
    );
    await expect(stored(Object.fromEntries(metadata))).toMatchFileSnapshot(file('oauth-metadata'));
  });

  it('registers clients for the callbacks it allows', async () => {
    const { status, body } = await register([REDIRECT, 'http://localhost:1234/callback']);
    expect(status).toBe(201);
    expect(body).toMatchObject({
      client_name: 'Claude',
      redirect_uris: [REDIRECT, 'http://localhost:1234/callback'],
      token_endpoint_auth_method: 'none',
    });
    expect(body.client_secret).toBeUndefined();
    expect(sealer.open('client', body.client_id as string)).toMatchObject({
      r: [REDIRECT, 'http://localhost:1234/callback'],
      n: 'Claude',
    });
    for (const uri of ['https://evil.example.com/cb', 'http://localhost.example.com/']) {
      expect(await register([uri])).toMatchObject({
        status: 400,
        body: { error: 'invalid_client_metadata' },
      });
    }
  });

  it('shows a sign-in page that can only talk to itself', async () => {
    const page = await authorize();
    expect(page.status).toBe(200);
    expect(page.headers.get('content-type')).toMatch(/^text\/html/);
    expect(page.headers.get('content-security-policy')).toContain("default-src 'none'");
    expect(page.headers.get('content-security-policy')).toContain("frame-ancestors 'none'");
    expect(page.headers.get('cache-control')).toBe('no-store');
    const html = await page.text();
    const request = /name="request" value="([^"]+)"/.exec(html)?.[1] ?? '';
    expect(sealer.open('request', request)).toMatchObject({
      cid: fingerprint(clientId),
      r: REDIRECT,
      cc: challenge,
      st: 'xyz',
      n: 'Claude',
    });

    const login = (form: Record<string, string>) =>
      fetch(url('/login'), { method: 'POST', body: new URLSearchParams(form), redirect: 'manual' });
    expect((await login({ request, apple_id: '', app_password: '' })).status).toBe(400);
    expect((await login({ request: 'forged', apple_id: 'a', app_password: 'b' })).status).toBe(400);
  });

  it('sends nobody to a callback the client did not register', async () => {
    const other = await authorize({ redirect_uri: 'https://evil.example.com/cb' });
    expect(other.status).toBe(400);
    expect((await authorize({ client_id: 'forged' })).status).toBe(400);
    // The callback is fine, so this one is told what is wrong.
    const wrong = await authorize({ resource: 'https://other.example.com/mcp' });
    expect(wrong.status).toBe(302);
    const { searchParams } = new URL(wrong.headers.get('location') ?? '');
    expect(searchParams.get('error')).toBe('invalid_target');
    expect(searchParams.get('state')).toBe('xyz');
  });

  itWith('account_get_identity')(
    'swaps a code for tokens once, and the access token works',
    async () => {
      const sealed = code();
      const { status, body } = await exchange(sealed);
      expect(status).toBe(200);
      expect(body).toMatchObject({ token_type: 'Bearer', expires_in: 3600 });
      const cid = fingerprint(clientId);
      expect(sealer.open('access', body.access_token as string)).toMatchObject({
        cid,
        n: 'Claude',
        ...credentials,
      });
      expect(sealer.open('refresh', body.refresh_token as string)).toMatchObject({
        cid,
        n: 'Claude',
        ...credentials,
      });
      const { client, call } = await connect(server.url, `Bearer ${body.access_token as string}`);
      expect((await call('account_get_identity')).isError).toBe(false);
      await client.close();

      expect(await exchange(sealed)).toMatchObject({
        status: 400,
        body: { error: 'invalid_grant' },
      });
    },
  );

  it('refuses a code that is expired, forged, someone else’s or missing its proof', async () => {
    const invalid = { status: 400, body: { error: 'invalid_grant' } };
    expect(await exchange(code({ exp: now() - 1 }))).toMatchObject(invalid);
    expect(await exchange('forged')).toMatchObject(invalid);
    expect(await exchange(code({ cid: 'another' }))).toMatchObject(invalid);
    expect(await exchange(code(), { code_verifier: 'x'.repeat(43) })).toMatchObject(invalid);
    expect(await exchange(code(), { redirect_uri: 'http://localhost/' })).toMatchObject(invalid);
    expect(await exchange(code(), { resource: 'https://other.example.com/' })).toMatchObject({
      status: 400,
      body: { error: 'invalid_target' },
    });
    const refresh = { grant_type: 'refresh_token', client_id: clientId };
    expect(await token({ ...refresh, refresh_token: accessToken() })).toMatchObject(invalid);
  });
});

describe('limits and restarts', () => {
  itWith('account_get_identity')(
    'blocks an address after too many rejected passwords, and no other',
    async () => {
      const limited = await ServerUnderTest.start(icloud, { AUTH_FAILURE_LIMIT: '2' });
      try {
        const ask = (address: string, authorization = basic(APPLE_ID, 'wrong')) =>
          post(
            limited.url,
            {
              ...listTools,
              method: 'tools/call',
              params: { name: 'account_get_identity', arguments: {} },
            },
            { Authorization: authorization, 'X-Forwarded-For': address },
          );
        for (let i = 0; i < 2; i++) {
          const { result } = (await (await ask('203.0.113.1')).json()) as {
            result: { isError?: boolean };
          };
          expect(result.isError).toBe(true);
        }
        const blocked = await ask('203.0.113.1', basic());
        expect(blocked.status).toBe(429);
        expect(Number(blocked.headers.get('retry-after'))).toBeGreaterThan(0);
        expect((await ask('203.0.113.2', basic())).status).toBe(200);
        // Tokens hold a password that was right once, so they are never held up by this.
        expect((await ask('203.0.113.1', `Bearer ${accessToken()}`)).status).toBe(200);
      } finally {
        await limited.stop();
      }
    },
    40_000,
  );

  it('only serves the accounts and hosts it is told to', async () => {
    const strict = await ServerUnderTest.start(icloud, {
      ALLOWED_APPLE_IDS: 'you@icloud.com',
      ALLOWED_HOSTS: 'mcp.example.com',
    });
    try {
      expect((await post(strict.url, listTools)).status).toBe(403);
    } finally {
      await strict.stop();
    }
  }, 40_000);

  itWith('account_get_identity', 'calendar_delete_event')(
    'limits calls per account, counting previews as writes',
    async () => {
      const limited = await ServerUnderTest.start(icloud, {
        READ_CALLS_PER_MINUTE: '1',
        WRITE_CALLS_PER_MINUTE: '1',
      });
      const { client, call } = await connect(limited.url);
      try {
        const remove = { eventId: 'home/allday.ics' };
        expect((await call('account_get_identity')).isError).toBe(false);
        expect((await call('calendar_delete_event', remove)).isError).toBe(false);
        const read = await call('account_get_identity');
        const write = await call('calendar_delete_event', remove);
        expect([read.isError, write.isError]).toEqual([true, true]);
        await expect(stored({ read: read.text, write: write.text })).toMatchFileSnapshot(
          file('call-limits'),
        );
      } finally {
        await client.close();
        await limited.stop();
      }
    },
    40_000,
  );

  itWith('calendar_delete_event')(
    'accepts a preview’s token after a restart, and stops cleanly',
    async () => {
      const args = { eventId: 'home/allday.ics' };
      const first = await ServerUnderTest.start(icloud);
      const before = await connect(first.url);
      const { result } = await before.call('calendar_delete_event', args);
      await before.client.close();
      expect(await first.stop()).toBe(0);

      const { client, call } = await connect(server.url);
      const { confirmToken } = result;
      const done = await call('calendar_delete_event', { ...args, confirmToken });
      expect(done.result.status).toBe('done');
      expect(icloud.events.items.has('home/allday.ics')).toBe(false);
      await client.close();
    },
    40_000,
  );
});
