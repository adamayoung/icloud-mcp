import { mkdirSync, writeFileSync } from 'node:fs';
import { fingerprint, TokenSealer, type TokenKind } from '../../src/oauth/sealer.js';
import { encodeCursor } from '../../src/tools/account/cursor.js';
import {
  bindingHash,
  canonicalJson,
  CONFIRM_TTL_MS,
  WriteConfirmer,
} from '../../src/write/confirm.js';
import type { ConfirmVectors, CursorVectors, HashVectors, SealedVectors } from './vectors.js';

/**
 * Makes `test/fixtures/tokens`: tokens this server sealed, for checking that the Swift port opens
 * them (people stay signed in when it takes over) and that this server still does. Tokens have
 * random parts, so they are made once and kept: `npx tsx test/tokens/mint.ts`.
 */
const OUT = new URL('../fixtures/tokens/', import.meta.url);

// 00 01 02 ... 1f: nobody can mistake it for a real key.
const rootKey = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
const key = rootKey.toString('base64');
const appleId = 'me@icloud.com';
const issuedAt = Date.UTC(2026, 11, 27, 12);
const seconds = issuedAt / 1000;
const farFuture = Date.UTC(2100, 0, 1) / 1000;

const sealer = new TokenSealer(rootKey);
const credentials = { sub: appleId, pwd: 'abcd-efgh-ijkl-mnop' };
const redirect = 'https://claude.ai/api/mcp/auth_callback';
const challenge = 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM';

const client = { r: [redirect, 'http://localhost:8080/callback'], n: 'Claude', iat: seconds };
const clientId = sealer.seal('client', client);
const cid = fingerprint(clientId);
const jti = 'AAECAwQFBgcICQoLDA0ODw';

function sealed(): SealedVectors {
  const vector = (name: string, kind: TokenKind, payload: object, token?: string) => ({
    name,
    kind,
    token: token ?? sealer.seal(kind, payload),
    payload,
  });
  const access = { cid, n: 'Claude', exp: farFuture, ...credentials };
  const good = sealer.seal('access', access);
  const changed = (index: number, to?: number): string => {
    const raw = Buffer.from(good, 'base64url');
    const at = index < 0 ? raw.length + index : index;
    raw[at] = to ?? (raw[at] ?? 0) ^ 1;
    return raw.toString('base64url');
  };
  return {
    key,
    opens: [
      vector('a registered client', 'client', client, clientId),
      vector('a client with no name', 'client', { r: [redirect], iat: seconds }),
      vector('a pending sign-in', 'request', {
        cid,
        r: redirect,
        cc: challenge,
        st: 'state with "quotes", / and ünïcode 🎉',
        n: 'Claude',
        exp: seconds + 900,
      }),
      vector('an authorization code', 'code', {
        cid,
        r: redirect,
        cc: challenge,
        jti,
        exp: seconds + 60,
        ...credentials,
      }),
      vector('an access token', 'access', access, good),
      vector('an access token from before clients had names', 'access', {
        cid,
        exp: farFuture,
        ...credentials,
      }),
      vector('an expired access token, which still opens', 'access', {
        cid,
        n: 'Claude',
        exp: seconds - 1,
        ...credentials,
      }),
      vector('a refresh token', 'refresh', {
        cid,
        n: 'Claude',
        jti,
        exp: farFuture,
        ...credentials,
      }),
    ],
    refused: [
      { name: 'an access token opened as a refresh token', kind: 'refresh', token: good },
      { name: 'a changed version byte', kind: 'access', token: changed(0, 2) },
      { name: 'a changed IV', kind: 'access', token: changed(1) },
      { name: 'a changed tag', kind: 'access', token: changed(13) },
      { name: 'a changed last byte', kind: 'access', token: changed(-1) },
      {
        name: 'a token sealed with another key',
        kind: 'access',
        token: new TokenSealer(Buffer.alloc(32, 7)).seal('access', access),
      },
      { name: 'nothing after the tag', kind: 'access', token: good.slice(0, 38) },
      { name: 'an empty token', kind: 'access', token: '' },
      { name: 'padding', kind: 'access', token: `${good}=` },
      { name: 'characters outside base64url', kind: 'access', token: `${good.slice(0, -1)}+` },
      { name: 'a token that is too long', kind: 'access', token: 'A'.repeat(8193) },
    ],
  };
}

function confirm(): ConfirmVectors {
  const confirmer = new WriteConfirmer({ rootKey, now: () => issuedAt });
  const tool = 'mail_mark_read';
  const binding = bindingHash({ tool, args: { folder: 'INBOX', uid: 1, read: true }, preview: {} });
  const account = confirmer.forAccount(appleId);
  const { confirmToken: token } = account.issue(tool, binding);
  const at = issuedAt + 1000;
  const claim = account.check(tool, token);
  // Sealed with the OAuth key itself, not the one derived from it.
  const underRootKey = sealer.seal('confirm', {
    v: 1,
    t: tool,
    a: fingerprint(`account:${appleId}`),
    h: binding,
    exp: issuedAt + CONFIRM_TTL_MS,
    jti,
  });
  return {
    key,
    appleId,
    issuedAt,
    checks: [
      { name: 'as issued', appleId, tool, at, token, result: claim },
      {
        name: 'the same account, typed differently',
        appleId: ' Me@iCloud.com ',
        tool,
        at,
        token,
        result: claim,
      },
      {
        name: 'the last moment',
        appleId,
        tool,
        at: issuedAt + CONFIRM_TTL_MS - 1,
        token,
        result: claim,
      },
      {
        name: 'ten minutes later',
        appleId,
        tool,
        at: issuedAt + CONFIRM_TTL_MS,
        token,
        result: 'expired',
      },
      { name: 'another tool', appleId, tool: 'mail_flag_message', at, token, result: 'invalid' },
      { name: 'another account', appleId: 'you@icloud.com', tool, at, token, result: 'invalid' },
      {
        name: 'sealed under the root key',
        appleId,
        tool,
        at,
        token: underRootKey,
        result: 'invalid',
      },
    ],
  };
}

function hashes(): HashVectors {
  const values: unknown[] = [
    null,
    true,
    'text',
    0,
    -1,
    1.5,
    1e21,
    1e-7,
    9007199254740991,
    [],
    {},
    { b: 1, a: { d: [3, 'x', null], c: false } },
    // Keys are ordered by UTF-16 code unit: the emoji sorts before U+FF21.
    { Ａ: 1, '🎉': 2, é: 3, z: 4, Z: 5, a10: 6, a9: 7, '': 8 },
    'quotes " \\ / tab \t newline \n bell \u0007 delete \u007f line separator \u2028 ünï 🎉',
    {
      tool: 'mail_mark_read',
      args: { folder: 'INBOX', uid: 42, read: true },
      preview: { folder: 'INBOX', uid: 42, subject: 'Lunch?', read: { from: false, to: true } },
    },
  ];
  return {
    fingerprint: ['', 'a', `account:${appleId}`, 'ünïcode 🎉', clientId].map((value) => ({
      value,
      hash: fingerprint(value),
    })),
    binding: values.map((value) => ({
      value,
      canonical: canonicalJson(value),
      hash: bindingHash(value),
    })),
  };
}

function cursors(): CursorVectors {
  const value = {
    t: issuedAt,
    mail: { INBOX: { v: '1700000000', n: 512 }, 'Entwürfe/🎉': { v: '1', n: 1 } },
    cal: { home: 'https://example.com/sync/1', work: 'HwoQEgwAAAAAAAAAAAAAAAAYABgA' },
  };
  const good = encodeCursor(value);
  const plain = (json: string) => `c1.${Buffer.from(json).toString('base64url')}`;
  return {
    decodes: [
      { name: 'compressed', cursor: good, value },
      { name: 'only the time', cursor: encodeCursor({ t: issuedAt }), value: { t: issuedAt } },
      { name: 'the older uncompressed form', cursor: plain(JSON.stringify(value)), value },
      { name: 'unknown fields are dropped', cursor: plain('{"t":5,"x":1}'), value: { t: 5 } },
    ],
    refused: [
      { name: 'empty', cursor: '' },
      { name: 'an unknown version', cursor: `c3.${good.slice(3)}` },
      { name: 'cut short', cursor: good.slice(0, 40) },
      { name: 'not JSON', cursor: plain('{') },
      { name: 'no time', cursor: plain('{"mail":{}}') },
      { name: 'a negative time', cursor: plain('{"t":-1}') },
      {
        name: 'a UIDVALIDITY that is not a number',
        cursor: plain('{"t":1,"mail":{"A":{"v":"x","n":1}}}'),
      },
      { name: 'a UIDNEXT of 0', cursor: plain('{"t":1,"mail":{"A":{"v":"1","n":0}}}') },
      { name: 'too long', cursor: `c1.${'A'.repeat(32_766)}` },
    ],
  };
}

mkdirSync(OUT, { recursive: true });
for (const [name, vectors] of Object.entries({
  sealed: sealed(),
  confirm: confirm(),
  hashes: hashes(),
  cursors: cursors(),
})) {
  writeFileSync(new URL(`${name}.json`, OUT), `${JSON.stringify(vectors, null, 2)}\n`);
}
