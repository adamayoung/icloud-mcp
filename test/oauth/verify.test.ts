import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import type { ImapSession } from '../../src/tools/mail/session.js';
import { imapCredentialVerifier } from '../../src/oauth/verify.js';

const credentials = new AppleCredentials('me@icloud.com', 'abcd-efgh-ijkl-mnop');

describe('imapCredentialVerifier', () => {
  it('logs in and straight out again', async () => {
    const logout = vi.fn(() => Promise.resolve());
    const session = { logout, close: vi.fn() } as unknown as ImapSession;
    const verify = imapCredentialVerifier(() => Promise.resolve(session));
    await expect(verify(credentials)).resolves.toBe('ok');
    expect(logout).toHaveBeenCalledOnce();
  });

  it('reports an IMAP authentication failure as rejected', async () => {
    const error = Object.assign(new Error('Command failed'), { authenticationFailed: true });
    const verify = imapCredentialVerifier(() => Promise.reject(error));
    await expect(verify(credentials)).resolves.toBe('rejected');
  });

  it('throws when iCloud is unreachable', async () => {
    const verify = imapCredentialVerifier(() => Promise.reject(new Error('ETIMEDOUT')));
    await expect(verify(credentials)).rejects.toThrow('ETIMEDOUT');
  });
});
