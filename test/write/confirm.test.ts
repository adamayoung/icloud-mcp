import { randomBytes } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { TokenSealer } from '../../src/oauth/sealer.js';
import { bindingHash, canonicalJson, WriteConfirmer } from '../../src/write/confirm.js';

const ROOT = randomBytes(32);

function setup(rootKey: Buffer | undefined = ROOT) {
  const clock = { now: Date.parse('2026-12-03T12:00:00Z') };
  const confirmer = new WriteConfirmer({ rootKey, now: () => clock.now });
  return { clock, confirmer, me: confirmer.forAccount('me@icloud.com') };
}

describe('WriteConfirmer', () => {
  it('issues a token that checks out for the same tool and account', () => {
    const { me } = setup();
    const { confirmToken, expiresAt } = me.issue('mail_move_message', 'hash-1');
    expect(expiresAt).toBe('2026-12-03T12:10:00.000Z');
    const claim = me.check('mail_move_message', confirmToken);
    expect(claim).toMatchObject({ binding: 'hash-1' });
  });

  it('treats the Apple ID case-insensitively', () => {
    const { confirmer, me } = setup();
    const { confirmToken } = me.issue('t', 'h');
    expect(confirmer.forAccount(' ME@iCloud.com ').check('t', confirmToken)).toMatchObject({
      binding: 'h',
    });
  });

  it('refuses a token for another tool or another Apple ID', () => {
    const { confirmer, me } = setup();
    const { confirmToken } = me.issue('mail_flag_message', 'h');
    expect(me.check('mail_trash_message', confirmToken)).toBe('invalid');
    expect(
      confirmer.forAccount('someone@icloud.com').check('mail_flag_message', confirmToken),
    ).toBe('invalid');
  });

  it('refuses a token once it has expired', () => {
    const { clock, me } = setup();
    const { confirmToken } = me.issue('t', 'h');
    clock.now += 10 * 60 * 1000 - 1;
    expect(typeof me.check('t', confirmToken)).toBe('object');
    clock.now += 1;
    expect(me.check('t', confirmToken)).toBe('expired');
  });

  it('lets a token be consumed once', () => {
    const { me } = setup();
    const claim = me.check('t', me.issue('t', 'h').confirmToken);
    if (typeof claim === 'string') throw new Error('expected a claim');
    expect(me.consume(claim)).toBe(true);
    expect(me.consume(claim)).toBe(false);
  });

  it('refuses tampered, garbage and foreign tokens', () => {
    const { me } = setup();
    const { confirmToken } = me.issue('t', 'h');
    const flipped = confirmToken.slice(0, -2) + (confirmToken.endsWith('AA') ? 'BB' : 'AA');
    expect(me.check('t', flipped)).toBe('invalid');
    expect(me.check('t', 'not a token')).toBe('invalid');
    expect(me.check('t', '')).toBe('invalid');
    // Another server's key.
    expect(setup(randomBytes(32)).me.check('t', confirmToken)).toBe('invalid');
  });

  it('uses a key derived from the root key, so OAuth tokens and confirm tokens never mix', () => {
    const { me } = setup();
    const oauth = new TokenSealer(ROOT);
    // An OAuth access token sealed with the root key is not a confirm token...
    expect(me.check('t', oauth.seal('access', { v: 1, t: 't' }))).toBe('invalid');
    // ...and even a "confirm" envelope under the raw root key is refused.
    const forged = oauth.seal('confirm', {
      v: 1,
      t: 't',
      a: 'x',
      h: 'h',
      exp: Number.MAX_SAFE_INTEGER,
      jti: 'j',
    });
    expect(me.check('t', forged)).toBe('invalid');
  });

  it('survives a restart when keyed from the root key, not when random', () => {
    const token = setup().me.issue('t', 'h').confirmToken;
    expect(typeof setup().me.check('t', token)).toBe('object');
    const fromRandom = new WriteConfirmer().forAccount('a@icloud.com').issue('t', 'h');
    expect(
      new WriteConfirmer().forAccount('a@icloud.com').check('t', fromRandom.confirmToken),
    ).toBe('invalid');
  });

  it('keeps the Apple ID and the binding out of the token text', () => {
    const { me } = setup();
    const { confirmToken } = me.issue('t', 'secret-binding');
    const decoded = Buffer.from(confirmToken, 'base64url').toString('latin1');
    expect(decoded).not.toContain('me@icloud.com');
    expect(decoded).not.toContain('secret-binding');
    expect(JSON.stringify(setup().confirmer)).toBe('"[WriteConfirmer]"');
  });
});

describe('bindingHash', () => {
  it('ignores key order and undefined values', () => {
    expect(bindingHash({ a: 1, b: [1, { c: 2, d: undefined }] })).toBe(
      bindingHash({ b: [1, { c: 2 }], a: 1 }),
    );
  });

  it('changes with any value', () => {
    expect(bindingHash({ a: 1 })).not.toBe(bindingHash({ a: 2 }));
    expect(bindingHash({ a: '1' })).not.toBe(bindingHash({ a: 1 }));
    expect(bindingHash({ a: [1, 2] })).not.toBe(bindingHash({ a: [2, 1] }));
  });

  it('serialises dates and bigints', () => {
    expect(canonicalJson({ d: new Date(0), n: 5n })).toBe(
      '{"d":"1970-01-01T00:00:00.000Z","n":"5"}',
    );
  });
});
