// Writes exchanges.jsonl: what the TypeScript server answers to a scripted run of OAuth requests,
// one request and its response per line. OAuthServerTests sends the same requests to the Swift
// endpoints and holds every status, header and body to it.
//
//   npx tsx swift/Tests/Fixtures/OAuthServer/generate.mjs
//
// Sealed values differ on every run, so they are written as <sealed>, and a later request names
// an earlier answer's value as {{name}}. Everything else is fixed: run it again and only the
// lines whose behaviour changed differ.
import { createHash } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import request from 'supertest';
import { ToolCallLimiter } from '../../../../src/auth/callLimiter.ts';
import { FailedAuthLimiter } from '../../../../src/auth/rateLimiter.ts';
import { loadConfig } from '../../../../src/config.ts';
import { createApp } from '../../../../src/http/app.ts';
import { createLogger } from '../../../../src/util/logger.ts';

const BASE = 'https://mcp.example.com';
const RESOURCE = `${BASE}/mcp`;
const CLAUDE = 'https://claude.ai/api/mcp/auth_callback';
const EXTRA = 'https://app.example.com/cb?tenant=a+b&x=%7E';
const APPLE_ID = 'me@icloud.com';
const PASSWORD = 'abcd-efgh-ijkl-mnop';
const KEY = Buffer.from(Array.from({ length: 32 }, (_, i) => i)).toString('base64');
const VERIFIER = 'v'.repeat(43);
const CHALLENGE = createHash('sha256').update(VERIFIER).digest('base64url');
const START = Date.parse('2026-12-03T12:00:00Z');

const clock = { now: START };
const icloud = { answer: 'ok' };
const logs = [];
const now = () => clock.now;
const app = createApp(
  loadConfig({ PUBLIC_URL: BASE, OAUTH_TOKEN_KEY: KEY, OAUTH_REDIRECT_URIS: EXTRA }),
  {
    // The server's own limits, on this script's clock: three failures per address in 15 minutes,
    // and ten sign-in attempts per Apple ID a minute.
    limiter: new FailedAuthLimiter({ limit: 3, windowMs: 900_000, now }),
    callLimiter: new ToolCallLimiter({
      read: [],
      write: [],
      login: [
        { limit: 10, windowMs: 60_000 },
        { limit: 60, windowMs: 3_600_000 },
      ],
      now,
    }),
    logger: createLogger({ level: 'debug', sink: (line) => logs.push(JSON.parse(line)) }),
    toolModules: [],
    verifier: (credentials) => {
      if (icloud.answer === 'unreachable') return Promise.reject(new Error('ETIMEDOUT'));
      const right = credentials.appleId === APPLE_ID && credentials.appPassword === PASSWORD;
      return Promise.resolve(right && icloud.answer === 'ok' ? 'ok' : 'rejected');
    },
    now,
  },
);

const saved = {};
const fill = (text) =>
  text
    .replace(/\{\{basic:(\w+)\}\}/g, (_, name) =>
      Buffer.from(`${saved[name]}:unused`).toString('base64'),
    )
    .replace(/\{\{(\w+)\}\}/g, (_, name) => saved[name]);
const filled = (fields) =>
  Object.fromEntries(
    Object.entries(fields)
      .filter(([, v]) => v !== undefined)
      .map(([k, v]) => [k, Array.isArray(v) ? v : fill(v)]),
  );
const sealed = (text) => text.replace(/[A-Za-z0-9_-]{80,}/g, '<sealed>');
const IGNORED = new Set(['date', 'connection', 'etag', 'content-length', 'keep-alive']);

async function send(step) {
  let call = request(app)[step.method.toLowerCase()](step.path);
  if (step.query !== undefined) call = call.query(filled(step.query));
  if (step.ip !== undefined) call = call.set('X-Forwarded-For', step.ip);
  for (const [name, value] of Object.entries(step.headers ?? {}))
    call = call.set(name, fill(value));
  if (step.form !== undefined) call = call.type('form').send(filled(step.form));
  else if (step.json !== undefined) call = call.send(step.json);
  else if (step.raw !== undefined)
    call = call.set('Content-Type', step.raw.type).send(step.raw.body);
  return call;
}

const lines = [];
async function step(spec) {
  const { repeat = 0, advanceMs = 0, ...recorded } = spec;
  clock.now += advanceMs;
  if (spec.icloud !== undefined) icloud.answer = spec.icloud;
  for (let i = 0; i < repeat; i += 1) await send(spec);
  logs.length = 0;
  const res = await send(spec);
  for (const [name, source] of Object.entries(spec.save ?? {})) {
    if (source === 'html') saved[name] = /name="request" value="([^"]+)"/.exec(res.text)[1];
    else if (source === 'location') {
      if (res.headers.location === undefined)
        throw new Error(`${spec.name}: ${res.status} ${JSON.stringify(logs)}`);
      saved[name] = new URL(res.headers.location).searchParams.get('code');
    } else saved[name] = res.body[source];
  }
  const headers = Object.fromEntries(
    Object.entries(res.headers)
      .filter(([name]) => !IGNORED.has(name))
      .map(([name, value]) => [name, sealed(String(value))]),
  );
  lines.push(
    JSON.stringify({
      ...recorded,
      repeat,
      advanceMs,
      response: { status: res.status, headers, body: sealed(res.text ?? '') },
      logs: logs
        .filter((line) => line.msg.startsWith('oauth'))
        .map(({ level, msg, ip, reason, scope }) => ({ level, msg, ip, reason, scope })),
    }),
  );
}

const get = (name, path, extra = {}) => step({ name, method: 'GET', path, ...extra });
const register = (name, json, extra = {}) =>
  step({ name, method: 'POST', path: '/register', json, ...extra });
const authorizeQuery = (extra = {}) => ({
  response_type: 'code',
  client_id: '{{client}}',
  redirect_uri: CLAUDE,
  code_challenge: CHALLENGE,
  code_challenge_method: 'S256',
  state: 'xyz',
  resource: RESOURCE,
  ...extra,
});
const authorize = (name, extra = {}, more = {}) =>
  get(name, '/authorize', { query: authorizeQuery(extra), ...more });
const login = (name, form, extra = {}) =>
  step({
    name,
    method: 'POST',
    path: '/login',
    form: { request: '{{request}}', ...form },
    ...extra,
  });
const token = (name, form, extra = {}) =>
  step({ name, method: 'POST', path: '/token', form, ...extra });
const codeGrant = (extra = {}) => ({
  grant_type: 'authorization_code',
  client_id: '{{client}}',
  code: '{{code}}',
  code_verifier: VERIFIER,
  redirect_uri: CLAUDE,
  resource: RESOURCE,
  ...extra,
});
const refreshGrant = (extra = {}) => ({
  grant_type: 'refresh_token',
  client_id: '{{client}}',
  refresh_token: '{{refresh}}',
  ...extra,
});
const signIn = async (name, query = {}, ip, advanceMs = 0) => {
  await authorize(`${name}: the sign-in page`, query, {
    save: { request: 'html' },
    ip,
    advanceMs,
    icloud: 'ok',
  });
  await login(
    `${name}: signing in`,
    { apple_id: APPLE_ID, app_password: PASSWORD },
    { save: { code: 'location' }, ip },
  );
};

// Discovery
await get('authorization server metadata', '/.well-known/oauth-authorization-server');
await get('protected resource metadata', '/.well-known/oauth-protected-resource/mcp');
await get('protected resource metadata at the root', '/.well-known/oauth-protected-resource');
await get('metadata with a trailing slash', '/.well-known/oauth-authorization-server/');
await get('metadata in other letter case', '/.Well-Known/OAuth-Authorization-Server');
await step({
  name: 'a metadata preflight',
  method: 'OPTIONS',
  path: '/.well-known/oauth-authorization-server',
  headers: {
    Origin: 'https://x.example',
    'Access-Control-Request-Headers': 'mcp-protocol-version',
  },
});
await step({
  name: 'a POST to metadata',
  method: 'POST',
  path: '/.well-known/oauth-protected-resource',
});
await step({
  name: 'a HEAD of metadata',
  method: 'HEAD',
  path: '/.well-known/oauth-authorization-server',
});

// Registration
await register(
  'registering Claude and a loopback redirect',
  {
    redirect_uris: [CLAUDE, 'http://localhost:3118/callback'],
    client_name: 'Claude',
    token_endpoint_auth_method: 'none',
    scope: 'a b',
    client_uri: 'https://claude.ai',
    grant_types: ['authorization_code'],
    logo_uri: '',
    unknown: { any: 'thing' },
  },
  { save: { client: 'client_id' } },
);
await register(
  'registering one redirect and no name',
  { redirect_uris: [CLAUDE] },
  { save: { single: 'client_id' } },
);
await register(
  'registering the configured extra redirect',
  { redirect_uris: [EXTRA] },
  { save: { extra: 'client_id' } },
);
await register(
  'registering every kind of loopback',
  {
    redirect_uris: [
      'http://127.0.0.1/callback',
      'http://[::1]:3118/callback',
      'http://LOCALHOST:1/cb?x=1',
    ],
    client_name: 'Local <app> & "co"',
  },
  { save: { local: 'client_id' } },
);
await register('a name longer than 100 characters', {
  redirect_uris: [CLAUDE],
  client_name: 'n'.repeat(150),
});
for (const uri of [
  'https://evil.example.com/callback',
  'http://claude.ai/api/mcp/auth_callback',
  'https://claude.ai/api/mcp/auth_callback/../x',
  'http://localhost.evil.com/callback',
  'http://user@localhost/callback',
  'http://localhost/callback#fragment',
  'https://localhost/callback',
  'https://app.example.com/cb',
  'custom:/callback',
]) {
  await register(`refusing the redirect ${uri}`, { redirect_uris: [uri] });
}
await register('no redirect_uris', {});
await register('an empty list of redirect_uris', { redirect_uris: [] });
await register('six redirect_uris', { redirect_uris: Array(6).fill(CLAUDE) });
await register('a redirect that is not a URL', { redirect_uris: ['nope'] });
await register('a script redirect and other wrong fields', {
  redirect_uris: ['javascript:alert(1)', 5, 'http://'],
  client_name: 5,
  grant_types: 'x',
  contacts: [1, null],
  client_uri: 'nope',
  scope: null,
});
await register('redirect_uris that is text', { redirect_uris: 'x' });
await register('a JSON array', []);
await step({
  name: 'a body that is not JSON',
  method: 'POST',
  path: '/register',
  raw: { type: 'application/json', body: '{bad' },
});
await step({
  name: 'a JSON body that is text',
  method: 'POST',
  path: '/register',
  raw: { type: 'application/json', body: '"text"' },
});
await step({
  name: 'an empty JSON body',
  method: 'POST',
  path: '/register',
  raw: { type: 'application/json', body: '' },
});
await step({
  name: 'a form sent to /register',
  method: 'POST',
  path: '/register',
  form: { a: 'b' },
});
await step({
  name: 'a registration over 100 kB',
  method: 'POST',
  path: '/register',
  json: { redirect_uris: [CLAUDE], client_name: 'n'.repeat(110_000) },
});
await get('a GET of /register', '/register');
await step({ name: 'a /register preflight', method: 'OPTIONS', path: '/register' });

// Authorization
await authorize('the sign-in page', {}, { save: { request: 'html' } });
await step({
  name: 'the sign-in page by POST',
  method: 'POST',
  path: '/authorize',
  form: authorizeQuery(),
});
await step({
  name: 'a JSON POST to /authorize',
  method: 'POST',
  path: '/authorize',
  json: authorizeQuery(),
});
await authorize('the page for a loopback redirect on another port', {
  redirect_uri: 'http://localhost:9999/callback',
});
await authorize('a loopback redirect on another path', {
  redirect_uri: 'http://localhost:3118/other',
});
await authorize('the page for an IPv6 loopback redirect', {
  client_id: '{{local}}',
  redirect_uri: 'http://[::1]:4000/callback',
});
await authorize('the page for an escaped client name', {
  client_id: '{{local}}',
  redirect_uri: 'http://127.0.0.1:5000/callback',
});
await authorize('the redirect left out with one registered', {
  client_id: '{{single}}',
  redirect_uri: undefined,
});
await authorize('the redirect left out with two registered', { redirect_uri: undefined });
await authorize('no state and no resource', { state: undefined, resource: undefined });
await authorize('an empty state', { state: '' });
await get('no parameters', '/authorize');
await authorize('a forged client_id', { client_id: 'forged' });
await authorize('a client_id given twice', { client_id: ['a', 'b'] });
await authorize('an unregistered redirect', { redirect_uri: 'https://x.example/cb' });
await authorize('a redirect that is not a URL', { redirect_uri: 'nope' });
await authorize('the plain challenge method', { code_challenge_method: 'plain' });
await authorize('the token response type', { response_type: 'token' });
await authorize('nothing but the client', {
  response_type: undefined,
  code_challenge: undefined,
  code_challenge_method: undefined,
  state: ['a', 'b'],
});
await authorize('a short challenge', { code_challenge: 'abc' });
await authorize('a challenge of 129 characters', { code_challenge: 'c'.repeat(129) });
await authorize('another resource', { resource: 'https://other.example/mcp' });
await authorize('another resource and no state', {
  state: undefined,
  resource: 'https://other.example/mcp',
});
await authorize('a resource that is not a URL', { resource: 'nope' });
await authorize('a resource with another scheme', { resource: 'foo:bar' });
await authorize('a resource with a query', { resource: `${RESOURCE}?x=1` });
await authorize('a resource on another path', { resource: `${BASE}/other` });
for (const resource of [BASE, `${BASE}/`, `${RESOURCE}/`, 'HTTPS://MCP.EXAMPLE.COM:443/mcp']) {
  await authorize(`the resource ${resource}`, { resource });
}
await authorize('a state of 4097 bytes', { state: 's'.repeat(4097) });
await authorize('an error sent to a redirect with a query', {
  client_id: '{{extra}}',
  redirect_uri: EXTRA,
  state: 'a b&c',
  resource: 'https://other.example/',
});
await step({ name: 'a PUT to /authorize', method: 'PUT', path: '/authorize' });
await step({ name: 'an OPTIONS to /authorize', method: 'OPTIONS', path: '/authorize' });

// Sign-in
await login(
  'a wrong password',
  { apple_id: APPLE_ID, app_password: 'wrong-pass-word-xxxx' },
  { ip: '203.0.113.1' },
);
await login('nothing filled in', {});
await login('an Apple ID with markup and no password', { apple_id: ' <b>"me"&\'you\'</b> ' });
await login('an Apple ID given twice', { apple_id: ['a', 'b'], app_password: 'x' });
await login('an Apple ID over 320 characters', { apple_id: 'a'.repeat(321), app_password: 'x' });
await login('a password over 128 characters', {
  apple_id: APPLE_ID,
  app_password: 'p'.repeat(129),
});
await step({
  name: 'a forged sign-in request',
  method: 'POST',
  path: '/login',
  form: { request: 'abc', apple_id: APPLE_ID, app_password: PASSWORD },
});
await step({
  name: 'no sign-in request',
  method: 'POST',
  path: '/login',
  form: { apple_id: APPLE_ID },
});
await step({ name: 'a JSON sign-in', method: 'POST', path: '/login', json: { request: 'abc' } });
await step({
  name: 'an access token as the sign-in request',
  method: 'POST',
  path: '/login',
  form: { request: '{{client}}', apple_id: APPLE_ID, app_password: PASSWORD },
});
await get('a GET of /login', '/login');
await login(
  'iCloud out of reach',
  { apple_id: APPLE_ID, app_password: PASSWORD },
  { icloud: 'unreachable' },
);
await login(
  'signing in, with spaces typed',
  { apple_id: ` ${APPLE_ID} `, app_password: ' abcd-efgh-\tijkl -mnop ' },
  { icloud: 'ok', save: { code: 'location' } },
);

// Tokens
await token('a wrong verifier', codeGrant({ code_verifier: 'w'.repeat(43) }));
await token('another redirect', codeGrant({ redirect_uri: 'https://x.example' }));
await token('another resource', codeGrant({ resource: 'https://x.example' }));
await token('a resource that is not a URL', codeGrant({ resource: 'nope' }));
await token('a code for another client', codeGrant({ client_id: '{{single}}' }));
await token('exchanging the code', codeGrant(), {
  save: { access: 'access_token', refresh: 'refresh_token' },
});
await token('the code again', codeGrant());
await token('no client', { grant_type: 'authorization_code' });
await token('a forged client', codeGrant({ client_id: 'x' }));
await token('no grant type', { client_id: '{{client}}' });
await token('the password grant', { client_id: '{{client}}', grant_type: 'password' });
await token('no code or verifier', { client_id: '{{client}}', grant_type: 'authorization_code' });
await token('a forged code', codeGrant({ code: 'zzz' }));
await token('a refresh token as the code', codeGrant({ code: '{{refresh}}' }));
await get('a GET of /token', '/token');
await step({
  name: 'a /token preflight',
  method: 'OPTIONS',
  path: '/token',
  headers: { Origin: 'https://x.example' },
});
await step({
  name: 'a JSON body sent to /token',
  method: 'POST',
  path: '/token',
  json: codeGrant(),
});
await step({
  name: 'a form over 64 kB',
  method: 'POST',
  path: '/token',
  form: { client_id: 'c'.repeat(70_000) },
});
await token('a refresh for another resource', refreshGrant({ resource: 'https://x.example/mcp' }));
await token('a refresh by another client', refreshGrant({ client_id: '{{single}}' }));
await token('a refresh with iCloud out of reach', refreshGrant(), { icloud: 'unreachable' });
await token('refreshing', refreshGrant({ scope: 'a', resource: BASE }), {
  icloud: 'ok',
  headers: { Origin: 'https://x.example' },
  save: { rotated: 'refresh_token' },
});
await token('the spent refresh token', refreshGrant());
await token('a forged refresh token', refreshGrant({ refresh_token: 'x' }));
await token('an access token as the refresh token', refreshGrant({ refresh_token: '{{access}}' }));
await token('no refresh token', { grant_type: 'refresh_token', client_id: '{{client}}' });
await token(
  'a refresh after iCloud stopped accepting the password',
  refreshGrant({ refresh_token: '{{rotated}}' }),
  { icloud: 'rejected' },
);

// The client_id in a Basic header, and the other kinds of redirect
await signIn('a second sign-in');
await step({
  name: 'the client in a Basic header',
  method: 'POST',
  path: '/token',
  headers: { Authorization: 'Basic {{basic:client}}' },
  form: { grant_type: 'authorization_code', code: '{{code}}', code_verifier: VERIFIER },
});
await step({
  name: 'a Basic header that is not base64',
  method: 'POST',
  path: '/token',
  headers: { Authorization: 'Basic !!!' },
  form: { grant_type: 'authorization_code' },
});
await signIn('a loopback sign-in', {
  client_id: '{{local}}',
  redirect_uri: 'http://127.0.0.1:5000/callback',
  state: undefined,
});
await signIn('a sign-in to a redirect with a query', {
  client_id: '{{extra}}',
  redirect_uri: EXTRA,
  state: 'a b&c=d/é',
});
await signIn('a sign-in with an empty state', { state: '' });
await signIn('a sign-in with a long awkward state', { state: '"\\'.repeat(1000) });

// Limits
await login(
  'a fourth wrong password from one address',
  { apple_id: APPLE_ID, app_password: 'wrong' },
  { ip: '203.0.113.1', repeat: 2 },
);
for (let i = 0; i < 10; i += 1) {
  await login(
    `wrong password ${i + 1} for one Apple ID`,
    { apple_id: 'other@icloud.com', app_password: 'wrong' },
    { ip: `198.51.100.${i}` },
  );
}
await login(
  'an eleventh attempt on that Apple ID',
  { apple_id: ' OTHER@icloud.com', app_password: 'wrong' },
  { ip: '198.51.100.99' },
);
await register(
  'a 31st registration from one address',
  { redirect_uris: [CLAUDE] },
  { ip: '203.0.113.9', repeat: 30 },
);
await authorize('a 101st authorization from one address', {}, { ip: '203.0.113.9', repeat: 100 });
await token(
  'a 101st token request from one address',
  { grant_type: 'x' },
  { ip: '203.0.113.9', repeat: 100 },
);

// Time. A minute on, the Apple ID's ten attempts a minute are free again.
await signIn('a third sign-in', {}, '192.0.2.1', 60_000);
await token('a code after 61 seconds', codeGrant(), { advanceMs: 61_000, ip: '192.0.2.1' });
await authorize('a page left open', {}, { save: { request: 'html' }, ip: '192.0.2.1' });
await login(
  'signing in after 16 minutes',
  { apple_id: APPLE_ID, app_password: PASSWORD },
  { advanceMs: 16 * 60_000, ip: '192.0.2.1' },
);
await signIn('a fourth sign-in', {}, '192.0.2.2');
await token('exchanging the fourth code', codeGrant(), {
  ip: '192.0.2.2',
  save: { refresh: 'refresh_token' },
});
await token('a refresh after 31 days', refreshGrant(), {
  advanceMs: 31 * 86_400_000,
  ip: '192.0.2.2',
});

writeFileSync(new URL('exchanges.jsonl', import.meta.url), `${lines.join('\n')}\n`);
console.log(`${lines.length} exchanges`);
