import type { CallerClient } from '../audit/audit.js';
import type { AppleCredentials } from '../auth/credentials.js';
import type { Logger } from '../util/logger.js';
import type { WriteConfirmations } from '../write/confirm.js';

/**
 * Everything a tool handler needs about the current request. A new context (and a new MCP server)
 * is built for every HTTP request, so nothing here outlives the request that carried it.
 */
export interface ToolContext {
  /** The caller's Apple ID and app-specific password. Pass to IMAP/CalDAV; never log or return. */
  readonly credentials: AppleCredentials;
  /** Request-scoped logger (already tagged with a request id). */
  readonly logger: Logger;
  /**
   * Call when iCloud rejects the credentials (IMAP `AUTHENTICATIONFAILED`, CalDAV 401). Counts
   * towards the caller's failed-auth rate limit, since only iCloud can tell a wrong password.
   */
  reportAuthFailure(): void;
  /**
   * Confirm tokens bound to this request's Apple ID. Write tools use them only through
   * `confirmWrite` in `src/tools/write.ts`.
   */
  readonly confirmations: WriteConfirmations;
  /** Who is calling (auth scheme, OAuth client), for the audit log. Unknown when left out. */
  readonly client?: CallerClient;
}
