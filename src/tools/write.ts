import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { z } from 'zod';
import { auditWrite, type AuditTarget } from '../audit/audit.js';
import type { ToolContext } from '../mcp/context.js';
import { bindingHash, type ConfirmRefusal } from '../write/confirm.js';
import { errorResult } from './result.js';

/**
 * Annotations for write tools. Every write goes through `confirmWrite`, so nothing changes on the
 * first call. `destructiveHint` marks writes that remove or replace something (moving mail to
 * Trash, deleting a draft or event); `WRITE` is for changes that only add or are easily undone.
 */
export const WRITE = {
  readOnlyHint: false,
  destructiveHint: false,
  idempotentHint: false,
  openWorldHint: true,
} as const;
export const DESTRUCTIVE_WRITE = { ...WRITE, destructiveHint: true } as const;

/** The input every write tool takes, alongside its own arguments. */
export const confirmToken = z
  .string()
  .min(1)
  .max(2048)
  .optional()
  .describe(
    'Leave out to get a preview of exactly what will change, plus a confirmToken. Show the ' +
      'preview to the user and, once they agree, call again with the same arguments and that ' +
      'confirmToken to apply it. Tokens last 10 minutes and work once.',
  );

/** Thrown (and mapped to a tool error) when a confirm token is refused. */
export class WriteConfirmationError extends Error {
  constructor(
    readonly tool: string,
    readonly reason: ConfirmRefusal,
  ) {
    super(confirmMessage(tool, reason));
    this.name = 'WriteConfirmationError';
  }
}

function confirmMessage(tool: string, reason: ConfirmRefusal): string {
  const again = `Nothing was changed. Call ${tool} again without confirmToken to get a new preview.`;
  switch (reason) {
    case 'expired':
      return `That confirmToken has expired. ${again}`;
    case 'used':
      return `That confirmToken has already been used. ${again}`;
    case 'invalid':
      return `That confirmToken is not valid for this action or account. ${again}`;
  }
}

/** The tool error for a refused confirm token, or undefined if `error` is something else. */
export function writeErrorResult(error: unknown): CallToolResult | undefined {
  return error instanceof WriteConfirmationError ? errorResult(error.message) : undefined;
}

export interface WriteRequest<Preview extends Record<string, unknown>> {
  tool: string;
  /** The tool's arguments (after zod defaults), without `confirmToken`. */
  args: Record<string, unknown>;
  confirmToken: string | undefined;
  /**
   * Work out what the write would do, from iCloud's current state, without changing anything.
   * Runs on both calls, so it must be deterministic: same state, same preview (no timestamps).
   * Throw (e.g. not found) to refuse the write.
   */
  preview: () => Promise<Preview>;
  /** Perform the write described by `preview`. Only called after a valid, unused token. */
  commit: (preview: Preview) => Promise<Record<string, unknown>>;
  /**
   * Labels for the audit line logged when the write is committed: ids, folder, subject or title.
   * `result` is the commit's result, or undefined when the commit failed. Metadata only: never
   * bodies, notes, recipient lists or anything secret (see `AuditTarget`).
   */
  audit: (preview: Preview, result: Record<string, unknown> | undefined) => AuditTarget;
}

/**
 * Preview, then commit. The one way a write tool changes anything.
 *
 * - No `confirmToken`: return `{ status: 'preview', preview, confirmToken, expiresAt }` and change
 *   nothing.
 * - With a token: check it was issued to this Apple ID for this tool, and hasn't expired. Re-run
 *   `preview`; if the arguments or iCloud's state no longer match what was previewed, return the
 *   new preview with a fresh token (`status: 'changed'`) instead of writing. Otherwise burn the
 *   token (single use) and `commit`.
 *
 * Nothing is stored except used token ids, so the server stays stateless.
 */
export async function confirmWrite<Preview extends Record<string, unknown>>(
  context: ToolContext,
  request: WriteRequest<Preview>,
): Promise<Record<string, unknown>> {
  const { tool, args, confirmToken: token } = request;

  // Check the token before touching iCloud's state any further.
  const claim = token === undefined ? undefined : context.confirmations.check(tool, token);
  if (typeof claim === 'string') throw new WriteConfirmationError(tool, claim);

  const preview = await request.preview();
  const binding = bindingHash({ tool, args, preview });

  if (claim === undefined || claim.binding !== binding) {
    const issued = context.confirmations.issue(tool, binding);
    return {
      status: claim === undefined ? 'preview' : 'changed',
      ...(claim === undefined
        ? {}
        : {
            note:
              'The arguments or the item changed since the preview, so nothing was done. ' +
              'This is the new preview.',
          }),
      preview,
      ...issued,
      next:
        'Nothing has changed yet. Show this preview to the user. If they agree, call ' +
        `${tool} again with the same arguments plus this confirmToken.`,
    };
  }

  if (!context.confirmations.consume(claim)) throw new WriteConfirmationError(tool, 'used');
  let result: Record<string, unknown>;
  try {
    result = await request.commit(preview);
  } catch (error) {
    audit(context, request, preview, undefined);
    throw error;
  }
  audit(context, request, preview, result);
  return { status: 'done', ...result };
}

function audit<Preview extends Record<string, unknown>>(
  context: ToolContext,
  request: WriteRequest<Preview>,
  preview: Preview,
  result: Record<string, unknown> | undefined,
): void {
  let target: AuditTarget;
  try {
    target = request.audit(preview, result);
  } catch {
    // Never let the audit line's labels break (or hide) the write itself.
    target = {};
  }
  auditWrite(context.logger, {
    tool: request.tool,
    outcome: result === undefined ? 'failed' : 'done',
    client: context.client,
    target,
  });
}
