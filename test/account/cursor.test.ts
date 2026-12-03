import { deflateRawSync } from 'node:zlib';
import { describe, expect, it } from 'vitest';
import {
  decodeCursor,
  encodeCursor,
  InvalidCursorError,
  type ChangeCursor,
} from '../../src/tools/account/cursor.js';

describe('change cursor', () => {
  const cursor: ChangeCursor = {
    t: 1_780_000_000_000,
    mail: { INBOX: { v: '123', n: 42 }, 'Sent Messages': { v: '9', n: 1 } },
    cal: { home: 'https://p42-caldav.icloud.com/123456/calendars/home/sync/1' },
  };

  it('round-trips', () => {
    const encoded = encodeCursor(cursor);
    expect(encoded).toMatch(/^c2\.[A-Za-z0-9_-]+$/);
    expect(decodeCursor(encoded)).toEqual(cursor);
  });

  it('still reads the older uncompressed c1 cursors', () => {
    const plain = `c1.${Buffer.from(JSON.stringify(cursor)).toString('base64url')}`;
    expect(decodeCursor(plain)).toEqual(cursor);
  });

  it('is compressed: a big account fits in well under half the plain size', () => {
    const big: ChangeCursor = {
      t: 1_780_000_000_000,
      mail: Object.fromEntries(
        Array.from({ length: 170 }, (_, i) => [
          `Archive/Projects/Folder ${i}`,
          { v: String(1_600_000_000 + i), n: 1000 + i },
        ]),
      ),
      cal: Object.fromEntries(
        Array.from({ length: 11 }, (_, i) => [
          `CAL-${i}-0000-1111-2222`,
          `https://p42-caldav.icloud.com/123456/calendars/CAL-${i}-0000-1111-2222/sync/${9000 + i}`,
        ]),
      ),
    };
    const plain = Buffer.from(JSON.stringify(big)).toString('base64url').length;
    const encoded = encodeCursor(big);
    expect(encoded.length).toBeLessThan(plain / 2);
    expect(decodeCursor(encoded)).toEqual(big);
  });

  it('refuses a cursor that inflates past the size limit', () => {
    const bomb = `c2.${deflateRawSync(Buffer.alloc(1024 * 1024, 32)).toString('base64url')}`;
    expect(bomb.length).toBeLessThan(32_768);
    expect(() => decodeCursor(bomb)).toThrow(InvalidCursorError);
  });

  it.each([
    ['empty', ''],
    ['wrong prefix', 'c3.e30'],
    ['not deflate', 'c2.e30'],
    ['not base64url', 'c1.***'],
    ['not JSON', `c1.${Buffer.from('nope').toString('base64url')}`],
    ['wrong shape', `c1.${Buffer.from('{"t":"x"}').toString('base64url')}`],
    [
      'bad uidvalidity',
      `c1.${Buffer.from('{"t":1,"mail":{"INBOX":{"v":"abc","n":1}}}').toString('base64url')}`,
    ],
    ['too long', `c1.${'A'.repeat(40_000)}`],
  ])('rejects %s', (_name, value) => {
    expect(() => decodeCursor(value)).toThrow(InvalidCursorError);
  });

  it('does not let a __proto__ key pollute lookups', () => {
    const json = '{"t":1,"mail":{"__proto__":{"v":"1","n":5}}}';
    const decoded = decodeCursor(`c1.${Buffer.from(json).toString('base64url')}`);
    expect(Object.prototype).not.toHaveProperty('v');
    expect(({} as Record<string, unknown>).n).toBeUndefined();
    expect(decoded.t).toBe(1);
  });
});
