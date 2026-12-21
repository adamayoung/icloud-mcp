import { describe, expect, it } from 'vitest';
import { AppleCredentials } from '../src/auth/credentials.js';
import { FailedAuthLimiter } from '../src/auth/rateLimiter.js';

function limiter(limit = 3, windowMs = 1_000, maxEntries?: number) {
  let now = 0;
  const instance = new FailedAuthLimiter({
    limit,
    windowMs,
    now: () => now,
    ...(maxEntries === undefined ? {} : { maxEntries }),
  });
  return { instance, advance: (ms: number) => (now += ms) };
}

describe('FailedAuthLimiter', () => {
  it('blocks a key once it reaches the limit, until the window ends', () => {
    const { instance, advance } = limiter();
    instance.recordFailure('a');
    instance.recordFailure('a');
    expect(instance.retryAfterMs('a')).toBe(0);
    instance.recordFailure('a');
    expect(instance.retryAfterMs('a')).toBe(1_000);
    advance(400);
    expect(instance.retryAfterMs('a')).toBe(600);
    advance(600);
    expect(instance.retryAfterMs('a')).toBe(0);
  });

  it('tracks keys independently', () => {
    const { instance } = limiter(1);
    instance.recordFailure('a');
    expect(instance.retryAfterMs('a')).toBeGreaterThan(0);
    expect(instance.retryAfterMs('b')).toBe(0);
  });

  const guess = (password: string) => new AppleCredentials('me@icloud.com', password);

  it('counts different credentials still being checked as possible failures', () => {
    const { instance } = limiter(3);
    instance.recordFailure('a');
    const first = instance.begin('a', guess('one'));
    const second = instance.begin('a', guess('two'));
    expect([first.allowed, second.allowed]).toEqual([true, true]);
    expect(instance.begin('a', guess('three'))).toEqual({ allowed: false, retryAfterMs: 1_000 });
    expect(instance.begin('b', guess('three')).allowed).toBe(true);

    if (first.allowed) {
      first.release();
      first.release(); // releasing twice frees one place
    }
    expect(instance.begin('a', guess('three')).allowed).toBe(true);
    expect(instance.begin('a', guess('four')).allowed).toBe(false);
  });

  it('gives parallel uses of the same credentials one place until the last ends', () => {
    const { instance } = limiter(1);
    const uses = Array.from({ length: 20 }, () => instance.begin('a', guess('one')));
    expect(uses.every((use) => use.allowed)).toBe(true);
    for (const use of uses.slice(1)) if (use.allowed) use.release();
    expect(instance.begin('a', guess('two')).allowed).toBe(false);
    if (uses[0]?.allowed === true) uses[0].release();
    expect(instance.begin('a', guess('two')).allowed).toBe(true);
  });

  it('refuses even credentials already being checked once the limit is reached', () => {
    const { instance } = limiter(1);
    instance.begin('a', guess('one'));
    instance.recordFailure('a');
    expect(instance.begin('a', guess('one')).allowed).toBe(false);
  });

  it('stays bounded in size', () => {
    const { instance } = limiter(1, 1_000, 2);
    instance.recordFailure('a');
    instance.recordFailure('b');
    instance.recordFailure('c');
    expect(instance.retryAfterMs('a')).toBe(0); // oldest evicted
    expect(instance.retryAfterMs('c')).toBeGreaterThan(0);
  });
});
