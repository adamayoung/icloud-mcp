import { inspect } from 'node:util';
import { describe, expect, it } from 'vitest';
import { AppleCredentials, parseBasicAuthorization } from '../src/auth/credentials.js';

const basic = (raw: string) => `Basic ${Buffer.from(raw, 'utf8').toString('base64')}`;

describe('parseBasicAuthorization', () => {
  it('parses an Apple ID and app-specific password', () => {
    const result = parseBasicAuthorization(basic('me@icloud.com:abcd-efgh-ijkl-mnop'));
    expect(result.ok).toBe(true);
    if (!result.ok) return;
    expect(result.credentials.appleId).toBe('me@icloud.com');
    expect(result.credentials.appPassword).toBe('abcd-efgh-ijkl-mnop');
  });

  it('accepts the scheme in any case and splits at the first colon', () => {
    const header = basic('me@icloud.com:pa:ss').replace('Basic', 'bAsIc');
    const result = parseBasicAuthorization(header);
    expect(result.ok && result.credentials.appPassword).toBe('pa:ss');
  });

  it.each([undefined, '', '   '])('reports %j as missing', (header) => {
    expect(parseBasicAuthorization(header)).toEqual({ ok: false, reason: 'missing' });
  });

  it.each([
    'Bearer abc',
    'Basic',
    'Basic not*base64',
    'Basic abc', // bad padding
    basic('no-colon'),
    basic(':password-only'),
    basic('me@icloud.com:'),
  ])('reports %j as malformed', (header) => {
    expect(parseBasicAuthorization(header)).toEqual({ ok: false, reason: 'malformed' });
  });
});

describe('AppleCredentials', () => {
  const creds = new AppleCredentials('me@icloud.com', 'super-secret-pass');

  it('redacts itself in JSON, inspect and string form', () => {
    for (const text of [JSON.stringify(creds), inspect(creds), `${creds.toString()}`]) {
      expect(text).not.toContain('super-secret-pass');
      expect(text).not.toContain('me@icloud.com');
    }
    expect(JSON.stringify({ nested: { creds } })).not.toContain('super-secret');
  });

  it('is immutable', () => {
    expect(Object.isFrozen(creds)).toBe(true);
  });

  it('rejects empty parts', () => {
    expect(() => new AppleCredentials('', 'x')).toThrow();
    expect(() => new AppleCredentials('x', '')).toThrow();
  });
});
