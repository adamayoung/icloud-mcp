import { describe, expect, it } from 'vitest';
import { loadConfig } from '../src/config.js';

describe('loadConfig', () => {
  it('uses container-friendly defaults', () => {
    expect(loadConfig({})).toEqual({
      host: '0.0.0.0',
      port: 3000,
      logLevel: 'info',
      allowedHosts: [],
      allowedAppleIds: [],
      authFailureLimit: 10,
      authFailureWindowMs: 900_000,
      trustProxy: 'loopback',
    });
  });

  it('parses lists and treats empty values as unset', () => {
    const config = loadConfig({
      PORT: '',
      ALLOWED_HOSTS: 'vm.tail1234.ts.net, localhost',
      ALLOWED_APPLE_IDS: 'Me@iCloud.com',
      AUTH_FAILURE_WINDOW_SECONDS: '60',
    });
    expect(config.port).toBe(3000);
    expect(config.allowedHosts).toEqual(['vm.tail1234.ts.net', 'localhost']);
    expect(config.allowedAppleIds).toEqual(['me@icloud.com']);
    expect(config.authFailureWindowMs).toBe(60_000);
  });

  it('parses TRUST_PROXY as loopback or a hop count', () => {
    expect(loadConfig({ TRUST_PROXY: 'loopback' }).trustProxy).toBe('loopback');
    expect(loadConfig({ TRUST_PROXY: '1' }).trustProxy).toBe(1);
    expect(() => loadConfig({ TRUST_PROXY: 'true' })).toThrow(/TRUST_PROXY/);
  });

  it('rejects invalid values', () => {
    expect(() => loadConfig({ PORT: 'abc' })).toThrow(/PORT/);
    expect(() => loadConfig({ LOG_LEVEL: 'loud' })).toThrow(/LOG_LEVEL/);
  });
});
