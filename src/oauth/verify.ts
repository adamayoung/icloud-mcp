import type { AppleCredentials } from '../auth/credentials.js';
import { connectToICloud, type ImapConnector } from '../tools/mail/session.js';

/**
 * Checks an Apple ID + app-specific password with iCloud. Resolves 'ok' or 'rejected'; throws
 * when iCloud can't be reached, so callers can tell "wrong password" from "try again".
 */
export type CredentialVerifier = (credentials: AppleCredentials) => Promise<'ok' | 'rejected'>;

/** Verifies by logging in to iCloud Mail over IMAP and logging straight out again. */
export function imapCredentialVerifier(
  connect: ImapConnector = connectToICloud,
): CredentialVerifier {
  return async (credentials) => {
    let session;
    try {
      session = await connect(credentials);
    } catch (error) {
      if (isAuthFailure(error)) return 'rejected';
      throw error;
    }
    try {
      await session.logout();
    } catch {
      session.close();
    }
    return 'ok';
  };
}

function isAuthFailure(error: unknown): boolean {
  return (
    typeof error === 'object' &&
    error !== null &&
    'authenticationFailed' in error &&
    error.authenticationFailed === true
  );
}
