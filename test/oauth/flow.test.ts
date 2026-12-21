import { createHash, randomBytes } from 'node:crypto';
import request from 'supertest';
import { describe, expect, it, vi } from 'vitest';
import { loadConfig } from '../../src/config.js';
import { createApp } from '../../src/http/app.js';
import type { CredentialVerifier } from '../../src/oauth/verify.js';
import { jsonResult } from '../../src/tools/result.js';
import type { ToolModule } from '../../src/tools/types.js';
import { createLogger } from '../../src/util/logger.js';

const BASE = 'https://mcp.example.com';
const RESOURCE = `${BASE}/mcp`;
const CLAUDE = 'https://claude.ai/api/mcp/auth_callback';
const APPLE_ID = 'me@icloud.com';
const PASSWORD = 'abcd-efgh-ijkl-mnop';
const KEY = randomBytes(32).toString('base64');
const MCP_HEADERS = { Accept: 'application/json, text/event-stream' };

const probeTools: ToolModule = {
  name: 'probe',
  register(server, context) {
    server.registerTool('whoami', { description: 'Echo the caller Apple ID' }, () =>
      jsonResult({ appleId: context.credentials.appleId }),
    );
    server.registerTool('caller', { description: 'Echo who is calling, for audit' }, () =>
      jsonResult({ client: context.client }),
    );
    server.registerTool('reject', { description: 'Simulate iCloud rejecting the password' }, () => {
      context.reportAuthFailure();
      return { content: [{ type: 'text', text: 'rejected' }], isError: true };
    });
  },
};

function setup(env: NodeJS.ProcessEnv = {}) {
  const lines: string[] = [];
  const clock = { now: Date.parse('2026-12-03T12:00:00Z') };
  const verifier = {
    calls: 0,
    answer: 'ok' as 'ok' | 'rejected' | 'unreachable',
    /** When set, answers wait for this. */
    gate: undefined as Promise<void> | undefined,
  };
  const verify: CredentialVerifier = async (credentials) => {
    verifier.calls += 1;
    await verifier.gate;
    if (verifier.answer === 'unreachable') throw new Error('ETIMEDOUT');
    const ok = credentials.appleId === APPLE_ID && credentials.appPassword === PASSWORD;
    return ok && verifier.answer === 'ok' ? 'ok' : 'rejected';
  };
  const app = createApp(
    loadConfig({ PUBLIC_URL: BASE, OAUTH_TOKEN_KEY: KEY, AUTH_FAILURE_LIMIT: '3', ...env }),
    {
      logger: createLogger({ level: 'debug', sink: (line) => lines.push(line) }),
      toolModules: [probeTools],
      verifier: verify,
      now: () => clock.now,
    },
  );
  return { app, lines, clock, verifier };
}

type App = ReturnType<typeof setup>['app'];

function pkce() {
  const verifier = randomBytes(32).toString('base64url');
  const challenge = createHash('sha256').update(verifier).digest('base64url');
  return { verifier, challenge };
}

async function register(app: App, redirectUris = [CLAUDE]) {
  const res = await request(app).post('/register').send({
    redirect_uris: redirectUris,
    client_name: 'Claude',
    token_endpoint_auth_method: 'none',
  });
  return res;
}

function authorizeQuery(clientId: string, challenge: string, extra: Record<string, string> = {}) {
  return {
    response_type: 'code',
    client_id: clientId,
    redirect_uri: CLAUDE,
    code_challenge: challenge,
    code_challenge_method: 'S256',
    state: 'xyz',
    resource: RESOURCE,
    ...extra,
  };
}

/** The sealed request hidden in the sign-in form. */
function hiddenRequest(html: string): string {
  const value = /name="request" value="([^"]+)"/.exec(html)?.[1];
  if (value === undefined) throw new Error('no request field');
  return value;
}

async function signIn(app: App, appleId = APPLE_ID, password = PASSWORD) {
  const client = (await register(app)).body.client_id as string;
  const { verifier, challenge } = pkce();
  const page = await request(app).get('/authorize').query(authorizeQuery(client, challenge));
  const login = await request(app)
    .post('/login')
    .type('form')
    .send({ request: hiddenRequest(page.text), apple_id: appleId, app_password: password });
  return { client, verifier, page, login };
}

async function tokens(app: App) {
  const { client, verifier, login } = await signIn(app);
  const code = new URL(login.headers.location as string).searchParams.get('code');
  const res = await request(app).post('/token').type('form').send({
    grant_type: 'authorization_code',
    client_id: client,
    code,
    code_verifier: verifier,
    redirect_uri: CLAUDE,
    resource: RESOURCE,
  });
  return { client, code, res };
}

const rpc = (method: string, params: Record<string, unknown> = {}) => ({
  jsonrpc: '2.0',
  id: 1,
  method,
  params,
});

function callWhoami(app: App, authorization: string) {
  return request(app)
    .post('/mcp')
    .set(MCP_HEADERS)
    .set('Authorization', authorization)
    .send(rpc('tools/call', { name: 'whoami', arguments: {} }));
}

describe('OAuth discovery', () => {
  it('challenges /mcp with a Bearer pointer to the protected resource metadata', async () => {
    const { app } = setup();
    const res = await request(app).post('/mcp').set(MCP_HEADERS).send(rpc('initialize'));
    expect(res.status).toBe(401);
    expect(res.headers['www-authenticate']).toBe(
      `Bearer resource_metadata="${BASE}/.well-known/oauth-protected-resource/mcp"`,
    );
  });

  it('serves RFC 9728 metadata naming the MCP URL and this issuer', async () => {
    const { app } = setup();
    for (const path of [
      '/.well-known/oauth-protected-resource/mcp',
      '/.well-known/oauth-protected-resource',
    ]) {
      const res = await request(app).get(path);
      expect(res.status).toBe(200);
      expect(res.body.resource).toBe(RESOURCE);
      expect(res.body.authorization_servers).toEqual([`${BASE}/`]);
    }
  });

  it('serves RFC 8414 metadata with S256 PKCE, DCR and public clients', async () => {
    const { app } = setup();
    const res = await request(app).get('/.well-known/oauth-authorization-server');
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({
      issuer: `${BASE}/`,
      authorization_endpoint: `${BASE}/authorize`,
      token_endpoint: `${BASE}/token`,
      registration_endpoint: `${BASE}/register`,
      code_challenge_methods_supported: ['S256'],
      grant_types_supported: ['authorization_code', 'refresh_token'],
    });
    expect(res.body.token_endpoint_auth_methods_supported).toContain('none');
    // RFC 9207: ChatGPT only uses its stable callback URL for servers that send `iss`.
    expect(res.body.authorization_response_iss_parameter_supported).toBe(true);
  });

  it('is off without PUBLIC_URL and OAUTH_TOKEN_KEY, keeping the Basic challenge', async () => {
    const lines: string[] = [];
    const app = createApp(loadConfig({}), {
      logger: createLogger({ sink: (l) => lines.push(l) }),
      toolModules: [probeTools],
    });
    expect((await request(app).get('/.well-known/oauth-authorization-server')).status).toBe(404);
    expect((await request(app).post('/register').send({})).status).toBe(404);
    const res = await request(app).post('/mcp').set(MCP_HEADERS).send(rpc('initialize'));
    expect(res.headers['www-authenticate']).toMatch(/^Basic /);
  });
});

describe('OAuth client registration', () => {
  it("registers Claude's callback and loopback redirects as public clients", async () => {
    const { app } = setup();
    const res = await register(app, [CLAUDE, 'http://localhost:3118/callback']);
    expect(res.status).toBe(201);
    expect(res.body.client_id).toMatch(/^[A-Za-z0-9_-]+$/);
    expect(res.body.client_secret).toBeUndefined();
    expect(res.body.token_endpoint_auth_method).toBe('none');
    const loopback = await register(app, ['http://127.0.0.1/callback']);
    expect(loopback.status).toBe(201);
  });

  it('refuses any other redirect URI', async () => {
    const { app } = setup();
    for (const uri of [
      'https://evil.example.com/callback',
      'http://claude.ai/api/mcp/auth_callback',
      'https://claude.ai/api/mcp/auth_callback/../x',
      'http://localhost.evil.com/callback',
    ]) {
      const res = await register(app, [uri]);
      expect(res.status, uri).toBe(400);
      expect(res.body.error).toBe('invalid_client_metadata');
    }
  });

  it('allows extra redirect URIs from OAUTH_REDIRECT_URIS, exactly', async () => {
    const { app } = setup({
      OAUTH_REDIRECT_URIS: 'https://app.example.com/cb, https://other.example.org/oauth/callback',
    });
    expect((await register(app, ['https://app.example.com/cb'])).status).toBe(201);
    expect((await register(app, ['https://other.example.org/oauth/callback'])).status).toBe(201);
    expect((await register(app, ['https://app.example.com/cb2'])).status).toBe(400);
  });

  it('refuses a forged client_id at /authorize', async () => {
    const { app } = setup();
    const res = await request(app)
      .get('/authorize')
      .query(authorizeQuery('forged', pkce().challenge));
    expect(res.status).toBe(400);
    expect(res.body.error).toBe('invalid_client');
  });

  it("refuses a redirect_uri the client didn't register", async () => {
    const { app } = setup();
    const client = (await register(app)).body.client_id as string;
    const res = await request(app)
      .get('/authorize')
      .query(
        authorizeQuery(client, pkce().challenge, { redirect_uri: 'http://localhost:1/callback' }),
      );
    expect(res.status).toBe(400);
  });
});

describe('OAuth sign-in', () => {
  it('shows a sign-in page that names the destination and cannot be framed', async () => {
    const { page } = await signIn(setup().app);
    expect(page.status).toBe(200);
    expect(page.text).toContain('claude.ai');
    expect(page.text).toContain('name="app_password"');
    expect(page.headers['content-security-policy']).toContain("frame-ancestors 'none'");
    expect(page.headers['content-security-policy']).toContain(
      "form-action 'self' https://claude.ai",
    );
    expect(page.headers['x-frame-options']).toBe('DENY');
    expect(page.headers['cache-control']).toBe('no-store');
  });

  it('redirects to the client with a code, state and issuer after iCloud accepts', async () => {
    const { app, verifier } = setup();
    const { login } = await signIn(app);
    expect(login.status).toBe(303);
    const location = new URL(login.headers.location as string);
    expect(`${location.origin}${location.pathname}`).toBe(CLAUDE);
    expect(location.searchParams.get('state')).toBe('xyz');
    expect(location.searchParams.get('iss')).toBe(`${BASE}/`);
    expect(location.searchParams.get('code')).toMatch(/^[A-Za-z0-9_-]+$/);
    expect(location.href).not.toContain(PASSWORD);
    expect(verifier.calls).toBe(1);
  });

  it('shows an error and counts a failure when iCloud rejects the password', async () => {
    const { app } = setup();
    const first = await signIn(app, APPLE_ID, 'wrong-pass-word-xxxx');
    expect(first.login.status).toBe(401);
    expect(first.login.text).toContain('iCloud didn&#39;t accept');
    expect(first.login.text).not.toContain('wrong-pass-word-xxxx');
    await signIn(app, APPLE_ID, 'wrong-pass-word-xxxx');
    await signIn(app, APPLE_ID, 'wrong-pass-word-xxxx');
    const blocked = await signIn(app);
    expect(blocked.login.status).toBe(429);
    expect(Number(blocked.login.headers['retry-after'])).toBeGreaterThan(0);
  });

  it('checks no more passwords at once than the failure limit allows', async () => {
    const { app, verifier } = setup();
    const client = (await register(app)).body.client_id as string;
    const page = await request(app)
      .get('/authorize')
      .query(authorizeQuery(client, pkce().challenge));
    const form = { request: hiddenRequest(page.text), apple_id: APPLE_ID };
    let open = () => {};
    verifier.gate = new Promise((resolve) => (open = resolve));
    const attempts = Array.from({ length: 8 }, (_, i) =>
      request(app)
        .post('/login')
        .type('form')
        .send({ ...form, app_password: `guess-${i}` })
        .then((res) => res.status),
    );
    expect(await Promise.race(attempts)).toBe(429);
    await vi.waitFor(() => expect(verifier.calls).toBe(3));
    open();
    const statuses = await Promise.all(attempts);
    expect(statuses.filter((status) => status === 401)).toHaveLength(3);
    expect(statuses.filter((status) => status === 429)).toHaveLength(5);
    expect(verifier.calls).toBe(3);
  });

  it('caps sign-in attempts per Apple ID across IPs', async () => {
    const { app, verifier } = setup();
    const client = (await register(app)).body.client_id as string;
    const page = await request(app)
      .get('/authorize')
      .query(authorizeQuery(client, pkce().challenge));
    const attempt = (ip: number, appleId = APPLE_ID) =>
      request(app)
        .post('/login')
        .set('X-Forwarded-For', `203.0.113.${ip}`)
        .type('form')
        .send({ request: hiddenRequest(page.text), apple_id: appleId, app_password: 'wrong' });
    for (let i = 0; i < 10; i += 1) expect((await attempt(i)).status).toBe(401);
    const blocked = await attempt(10, APPLE_ID.toUpperCase());
    expect(blocked.status).toBe(429);
    expect(Number(blocked.headers['retry-after'])).toBeGreaterThan(0);
    expect(verifier.calls).toBe(10);
    expect((await attempt(11, 'other@icloud.com')).status).toBe(401);
  });

  it('returns a long state unchanged', async () => {
    const { app } = setup();
    const client = (await register(app)).body.client_id as string;
    // Quotes and backslashes are the worst case: JSON and the URL both escape them.
    for (const state of ['s'.repeat(4096), '"\\'.repeat(1000)]) {
      const page = await request(app)
        .get('/authorize')
        .query(authorizeQuery(client, pkce().challenge, { state }));
      expect(page.status).toBe(200);
      const login = await request(app)
        .post('/login')
        .type('form')
        .send({ request: hiddenRequest(page.text), apple_id: APPLE_ID, app_password: PASSWORD });
      expect(login.status).toBe(303);
      expect(new URL(login.headers.location as string).searchParams.get('state')).toBe(state);
    }
  });

  it('refuses a state too long to return, instead of cutting it', async () => {
    const { app } = setup();
    const client = (await register(app)).body.client_id as string;
    const res = await request(app)
      .get('/authorize')
      .query(authorizeQuery(client, pkce().challenge, { state: 's'.repeat(4097) }));
    expect(res.status).toBe(302);
    const location = new URL(res.headers.location as string);
    expect(location.searchParams.get('error')).toBe('invalid_request');
    expect(location.searchParams.get('state')).toHaveLength(4097);
  });

  it('lets the sign-in form redirect to every kind of loopback address', async () => {
    const { app } = setup();
    for (const [redirect, source] of [
      ['http://127.0.0.1:3118/callback', 'http://127.0.0.1:3118'],
      ['http://localhost:3118/callback', 'http://localhost:3118'],
      // CSP has no way to name an IPv6 address.
      ['http://[::1]:3118/callback', 'http:'],
    ] as const) {
      const client = (await register(app, [redirect])).body.client_id as string;
      const page = await request(app)
        .get('/authorize')
        .query(authorizeQuery(client, pkce().challenge, { redirect_uri: redirect }));
      expect(page.status).toBe(200);
      expect(page.headers['content-security-policy']).toContain(`form-action 'self' ${source};`);
    }
  });

  it('enforces ALLOWED_APPLE_IDS before asking iCloud', async () => {
    const { app, verifier } = setup({ ALLOWED_APPLE_IDS: 'someone@icloud.com' });
    const { login } = await signIn(app);
    expect(login.status).toBe(403);
    expect(verifier.calls).toBe(0);
  });

  it("says so when iCloud can't be reached", async () => {
    const { app, verifier } = setup();
    verifier.answer = 'unreachable';
    const { login } = await signIn(app);
    expect(login.status).toBe(502);
    expect(login.text).toContain('Couldn&#39;t reach iCloud');
  });

  it('refuses a forged or expired sign-in request', async () => {
    const { app, clock } = setup();
    const forged = await request(app)
      .post('/login')
      .type('form')
      .send({ request: 'abc', apple_id: APPLE_ID, app_password: PASSWORD });
    expect(forged.status).toBe(400);

    const client = (await register(app)).body.client_id as string;
    const page = await request(app)
      .get('/authorize')
      .query(authorizeQuery(client, pkce().challenge));
    clock.now += 16 * 60 * 1000;
    const late = await request(app)
      .post('/login')
      .type('form')
      .send({ request: hiddenRequest(page.text), apple_id: APPLE_ID, app_password: PASSWORD });
    expect(late.status).toBe(400);
    expect(late.text).toContain('expired');
  });

  it('refuses a resource other than this MCP server', async () => {
    const { app } = setup();
    const client = (await register(app)).body.client_id as string;
    const res = await request(app)
      .get('/authorize')
      .query(authorizeQuery(client, pkce().challenge, { resource: 'https://other.example/mcp' }));
    expect(res.status).toBe(302);
    const location = new URL(res.headers.location as string);
    expect(location.searchParams.get('error')).toBe('invalid_target');
    expect(location.searchParams.get('iss')).toBe(`${BASE}/`);
  });

  it('accepts the bare origin as the resource, as some clients send', async () => {
    const { app } = setup();
    const client = (await register(app)).body.client_id as string;
    for (const resource of [BASE, `${BASE}/`, `${RESOURCE}/`]) {
      const res = await request(app)
        .get('/authorize')
        .query(authorizeQuery(client, pkce().challenge, { resource }));
      expect(res.status, resource).toBe(200);
    }
  });
});

describe('OAuth tokens', () => {
  it('exchanges the code for tokens that work on /mcp', async () => {
    const { app } = setup();
    const { res } = await tokens(app);
    expect(res.status).toBe(200);
    expect(res.headers['cache-control']).toBe('no-store');
    expect(res.body).toMatchObject({ token_type: 'Bearer', expires_in: 3600 });
    expect(JSON.stringify(res.body)).not.toContain(PASSWORD);

    const call = await callWhoami(app, `Bearer ${res.body.access_token}`);
    expect(call.status).toBe(200);
    expect(call.body.result.structuredContent).toEqual({ appleId: APPLE_ID });
  });

  it('takes the client_id from a Basic header (client_secret_basic clients)', async () => {
    const { app } = setup();
    const { client, verifier, login } = await signIn(app);
    const code = new URL(login.headers.location as string).searchParams.get('code');
    const res = await request(app)
      .post('/token')
      .type('form')
      .set('Authorization', `Basic ${Buffer.from(`${client}:unused`).toString('base64')}`)
      .send({ grant_type: 'authorization_code', code, code_verifier: verifier });
    expect(res.status).toBe(200);
    expect(res.body.token_type).toBe('Bearer');
  });

  it('rejects a wrong PKCE verifier', async () => {
    const { app } = setup();
    const { client, login } = await signIn(app);
    const code = new URL(login.headers.location as string).searchParams.get('code');
    const res = await request(app).post('/token').type('form').send({
      grant_type: 'authorization_code',
      client_id: client,
      code,
      code_verifier: pkce().verifier,
    });
    expect(res.status).toBe(400);
    expect(res.body.error).toBe('invalid_grant');
  });

  it('redeems a code once, for the client it was issued to, within a minute', async () => {
    const { app, clock } = setup();
    const { client, verifier, login } = await signIn(app);
    const code = new URL(login.headers.location as string).searchParams.get('code');
    const exchange = (clientId: string) =>
      request(app).post('/token').type('form').send({
        grant_type: 'authorization_code',
        client_id: clientId,
        code,
        code_verifier: verifier,
      });

    const other = (await register(app)).body.client_id as string;
    expect((await exchange(other)).body.error).toBe('invalid_grant');
    expect((await exchange(client)).status).toBe(200);
    expect((await exchange(client)).body.error).toBe('invalid_grant');

    const second = await signIn(app);
    clock.now += 61_000;
    const late = await request(app)
      .post('/token')
      .type('form')
      .send({
        grant_type: 'authorization_code',
        client_id: second.client,
        code: new URL(second.login.headers.location as string).searchParams.get('code'),
        code_verifier: second.verifier,
      });
    expect(late.body.error).toBe('invalid_grant');
  });

  it('rotates refresh tokens and refuses a spent one', async () => {
    const { app, verifier } = setup();
    const { client, res } = await tokens(app);
    const refresh = (token: string) =>
      request(app)
        .post('/token')
        .type('form')
        .send({ grant_type: 'refresh_token', client_id: client, refresh_token: token });

    const rotated = await refresh(res.body.refresh_token);
    expect(rotated.status).toBe(200);
    expect(rotated.body.refresh_token).not.toBe(res.body.refresh_token);
    expect(verifier.calls).toBe(2); // sign-in + refresh re-check
    expect((await callWhoami(app, `Bearer ${rotated.body.access_token}`)).status).toBe(200);

    const replay = await refresh(res.body.refresh_token);
    expect(replay.status).toBe(400);
    expect(replay.body.error).toBe('invalid_grant');
    expect((await refresh(rotated.body.refresh_token)).status).toBe(200);
  });

  it('ends the sign-in when iCloud no longer accepts the password', async () => {
    const { app, verifier } = setup();
    const { client, res } = await tokens(app);
    verifier.answer = 'rejected';
    const refreshed = await request(app).post('/token').type('form').send({
      grant_type: 'refresh_token',
      client_id: client,
      refresh_token: res.body.refresh_token,
    });
    expect(refreshed.status).toBe(400);
    expect(refreshed.body.error).toBe('invalid_grant');
  });

  it('caps the sign-in at the refresh token lifetime', async () => {
    const { app, clock } = setup({ OAUTH_REFRESH_TOKEN_TTL_SECONDS: '7200' });
    const { client, res } = await tokens(app);
    clock.now += 7201 * 1000;
    const refreshed = await request(app).post('/token').type('form').send({
      grant_type: 'refresh_token',
      client_id: client,
      refresh_token: res.body.refresh_token,
    });
    expect(refreshed.body.error).toBe('invalid_grant');
  });

  it('answers an expired or foreign token with invalid_token so Claude refreshes', async () => {
    const { app, clock } = setup();
    const { res } = await tokens(app);
    clock.now += 3601 * 1000;
    const expired = await callWhoami(app, `Bearer ${res.body.access_token}`);
    expect(expired.status).toBe(401);
    expect(expired.headers['www-authenticate']).toMatch(/^Bearer error="invalid_token"/);
    clock.now -= 3601 * 1000;
    expect((await callWhoami(app, `Bearer ${res.body.access_token}`)).status).toBe(200);

    // A refresh token, or a token sealed with another key, is not an access token.
    expect((await callWhoami(app, `Bearer ${res.body.refresh_token}`)).status).toBe(401);
    const otherKey = createApp(
      loadConfig({ PUBLIC_URL: BASE, OAUTH_TOKEN_KEY: randomBytes(32).toString('base64') }),
      { logger: createLogger({ level: 'silent' }), toolModules: [probeTools] },
    );
    expect((await callWhoami(otherKey, `Bearer ${res.body.access_token}`)).status).toBe(401);
  });

  it('applies ALLOWED_APPLE_IDS to bearer tokens too', async () => {
    const { res } = await tokens(setup().app);
    const restricted = setup({ ALLOWED_APPLE_IDS: 'someone@icloud.com' });
    const call = await callWhoami(restricted.app, `Bearer ${res.body.access_token}`);
    expect(call.status).toBe(403);
  });

  it("doesn't rate limit Claude's IPs when iCloud later rejects a bearer token's password", async () => {
    const { app } = setup();
    const { res } = await tokens(app);
    const bearer = `Bearer ${res.body.access_token}`;
    for (let i = 0; i < 4; i += 1) {
      await request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', bearer)
        .send(rpc('tools/call', { name: 'reject', arguments: {} }));
    }
    expect((await callWhoami(app, bearer)).status).toBe(200);
  });

  it('tells tools which OAuth client is calling, by fingerprint and name only', async () => {
    const { app } = setup();
    const { client, res } = await tokens(app);
    const call = (authorization: string) =>
      request(app)
        .post('/mcp')
        .set(MCP_HEADERS)
        .set('Authorization', authorization)
        .send(rpc('tools/call', { name: 'caller', arguments: {} }));

    const bearer = await call(`Bearer ${res.body.access_token}`);
    const seen = bearer.body.result.structuredContent.client as Record<string, string>;
    expect(seen).toEqual({ auth: 'oauth', id: expect.any(String) as unknown, name: 'Claude' });
    expect(seen.id).toHaveLength(22);
    expect(client).not.toContain(seen.id);

    const basic = `Basic ${Buffer.from(`${APPLE_ID}:${PASSWORD}`).toString('base64')}`;
    expect((await call(basic)).body.result.structuredContent).toEqual({
      client: { auth: 'basic' },
    });
  });

  it('keeps Basic auth working alongside OAuth', async () => {
    const { app } = setup();
    const basic = `Basic ${Buffer.from(`${APPLE_ID}:${PASSWORD}`).toString('base64')}`;
    const call = await callWhoami(app, basic);
    expect(call.status).toBe(200);
    expect(call.body.result.structuredContent).toEqual({ appleId: APPLE_ID });
  });

  it('never logs the password, Apple ID, codes or tokens', async () => {
    const { app, lines } = setup();
    const { code, res } = await tokens(app);
    await callWhoami(app, `Bearer ${res.body.access_token}`);
    await signIn(app, APPLE_ID, 'wrong-pass-word-xxxx');
    const log = lines.join('\n');
    expect(lines.length).toBeGreaterThan(0);
    for (const secret of [PASSWORD, APPLE_ID, code, res.body.access_token, KEY]) {
      expect(log).not.toContain(secret);
    }
    expect(log).not.toContain('wrong-pass-word-xxxx');
  });
});
