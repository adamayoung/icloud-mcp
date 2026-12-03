import type * as Dns from 'node:dns';
import type { LookupAddress } from 'node:dns';
import { describe, expect, it, vi } from 'vitest';

// Resolve every name to a public documentation-adjacent address, so the connect-time check
// passes and the request goes on to connect (which fails here, with no network).
vi.mock('node:dns', async (importOriginal) => {
  const actual = await importOriginal<typeof Dns>();
  return {
    ...actual,
    lookup: (
      _host: string,
      _options: unknown,
      callback: (error: null, addresses: LookupAddress[]) => void,
    ) => callback(null, [{ address: '203.0.114.1', family: 4 }]),
  };
});

const { httpsGet } = await import('../../src/tools/calendar/feed.js');

describe('httpsGet with a public address', () => {
  it('lets the connection go ahead when every resolved address is public', async () => {
    // Whatever happens next depends on the network (a timeout, a refusal, or a proxy's answer);
    // what matters is that the address check didn't stop it.
    const outcome = await httpsGet(new URL('https://feed.example.com/a.ics'), {
      timeoutMs: 500,
      maxBytes: 1024,
    }).catch((e: unknown) => e);
    if (outcome instanceof Error) {
      expect(outcome.message).not.toMatch(/public internet/);
      expect(outcome.message).not.toContain('feed.example.com');
    } else {
      expect(outcome).toHaveProperty('status');
    }
  });
});
