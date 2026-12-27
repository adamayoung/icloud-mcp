import { describe, expect, it } from 'vitest';
import { fingerprint, TokenSealer, type TokenKind } from '../../src/oauth/sealer.js';
import { decodeCursor, encodeCursor, InvalidCursorError } from '../../src/tools/account/cursor.js';
import { bindingHash, canonicalJson, WriteConfirmer } from '../../src/write/confirm.js';
import { fixture } from '../fixtures.js';
import type { ConfirmVectors, CursorVectors, HashVectors, SealedVectors } from './vectors.js';

/**
 * Tokens made earlier still work. If one of these fails, people would be signed out by the change:
 * don't mint new vectors to make it pass.
 */
const load = <T>(name: string): T => JSON.parse(fixture(`tokens/${name}.json`)) as T;

describe('stored OAuth tokens', () => {
  const { key, opens, refused } = load<SealedVectors>('sealed');
  const sealer = new TokenSealer(Buffer.from(key, 'base64'));

  it.each(opens)('opens $name', ({ kind, token, payload }) => {
    expect(sealer.open(kind as TokenKind, token)).toEqual(payload);
  });
  it.each(refused)('refuses $name', ({ kind, token }) => {
    expect(sealer.open(kind as TokenKind, token)).toBeUndefined();
  });
});

describe('stored confirm tokens', () => {
  const { key, checks } = load<ConfirmVectors>('confirm');

  it.each(checks)('checks one $name', ({ appleId, tool, at, token, result }) => {
    const confirmer = new WriteConfirmer({ rootKey: Buffer.from(key, 'base64'), now: () => at });
    expect(confirmer.forAccount(appleId).check(tool, token)).toEqual(result);
  });
});

describe('stored hashes', () => {
  const { fingerprint: fingerprints, binding } = load<HashVectors>('hashes');

  it.each(fingerprints)('fingerprints $value', ({ value, hash }) => {
    expect(fingerprint(value)).toBe(hash);
  });
  it.each(binding)('hashes $canonical', ({ value, canonical, hash }) => {
    expect(canonicalJson(value)).toBe(canonical);
    expect(bindingHash(value)).toBe(hash);
  });
});

describe('stored cursors', () => {
  const { decodes, refused } = load<CursorVectors>('cursors');

  it.each(decodes)('reads one: $name', ({ cursor, value }) => {
    expect(decodeCursor(cursor)).toEqual(value);
    expect(decodeCursor(encodeCursor(decodeCursor(cursor)))).toEqual(value);
  });
  it.each(refused)('refuses one: $name', ({ cursor }) => {
    expect(() => decodeCursor(cursor)).toThrow(InvalidCursorError);
  });
});
