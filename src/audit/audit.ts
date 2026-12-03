import type { Logger } from '../util/logger.js';

/** Who made a call: the auth scheme and, for OAuth, which registered client. */
export type CallerClient =
  | { auth: 'basic' }
  | {
      auth: 'oauth';
      /** Short fingerprint of the sealed client id (never the id itself, which is long). */
      id?: string;
      /** The name the client registered with, e.g. "Claude". */
      name?: string;
    };

/**
 * What a write touched, as flat labels: ids, folder names, a subject or event title, counts.
 * Never bodies, notes, addresses lists, tokens, passwords or feed URLs. Strings are cut to
 * `MAX_LABEL` characters.
 */
export type AuditTarget = Record<string, string | number | boolean | null | undefined>;

const MAX_LABEL = 120;

export interface AuditEvent {
  tool: string;
  outcome: 'done' | 'failed';
  client: CallerClient | undefined;
  target: AuditTarget;
}

/**
 * Write one audit line: a JSON log line with `msg: "audit"`, which App Service sends to Log
 * Analytics (AppServiceConsoleLogs). One per committed (or failed) write, never for previews.
 * The Apple ID isn't included: the server is single-account, and it's personal data.
 */
export function auditWrite(logger: Logger, event: AuditEvent): void {
  logger.info('audit', {
    audit: 'write',
    tool: event.tool,
    outcome: event.outcome,
    client: event.client ?? { auth: 'unknown' },
    target: cleanTarget(event.target),
  });
}

function cleanTarget(target: AuditTarget): AuditTarget {
  const out: AuditTarget = {};
  for (const [key, value] of Object.entries(target)) {
    if (value === undefined) continue;
    out[key] = typeof value === 'string' ? truncate(value) : value;
  }
  return out;
}

function truncate(value: string): string {
  const oneLine = value.replace(/[\r\n\t]+/g, ' ');
  return oneLine.length <= MAX_LABEL ? oneLine : `${oneLine.slice(0, MAX_LABEL - 1)}…`;
}
