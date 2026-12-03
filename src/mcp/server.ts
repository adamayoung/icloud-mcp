import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import type { ToolAnnotations } from '@modelcontextprotocol/sdk/types.js';
import { callRefusalMessage, type ToolCallLimiter } from '../auth/callLimiter.js';
import { errorResult } from '../tools/result.js';
import { defaultToolModules, type ToolModule } from '../tools/index.js';
import { SERVER_NAME, SERVER_VERSION } from '../version.js';
import type { ToolContext } from './context.js';

export const SERVER_INSTRUCTIONS =
  'Access to the iCloud Mail, Calendar and Contacts of the Apple ID in the request credentials. ' +
  'Mail is never sent and never permanently deleted. Tools that change anything work ' +
  'in two steps: called without confirmToken they only return a preview of exactly what would ' +
  'change and a confirmToken. Show the preview to the user and call the same tool again with the ' +
  'same arguments plus that confirmToken only once they agree. To follow new mail and calendar ' +
  'changes, call account_list_changes and pass back the cursor it returns.';

export interface McpServerOptions {
  /** Per-account tool call limits. Every tool call is counted when set. */
  limiter?: ToolCallLimiter;
}

/** Build an MCP server bound to one request's context, with every tool module registered. */
export function createMcpServer(
  context: ToolContext,
  modules: readonly ToolModule[] = defaultToolModules,
  options: McpServerOptions = {},
): McpServer {
  const server = new McpServer(
    { name: SERVER_NAME, version: SERVER_VERSION },
    { instructions: SERVER_INSTRUCTIONS },
  );
  if (options.limiter !== undefined) limitToolCalls(server, context, options.limiter);
  for (const module of modules) {
    module.register(server, context);
  }
  return server;
}

/**
 * Count every tool call against the caller's limits before its handler runs, so no tool can be
 * registered without them. Tools annotated `readOnlyHint: true` count as reads; anything else
 * (including a write's preview call) counts as a write. Arguments are validated before this runs,
 * so malformed calls aren't counted.
 */
function limitToolCalls(server: McpServer, context: ToolContext, limiter: ToolCallLimiter): void {
  type Handler = (...params: unknown[]) => unknown;
  const register = server.registerTool.bind(server);
  const limited = (name: string, config: { annotations?: ToolAnnotations }, handler: Handler) => {
    const kind = config.annotations?.readOnlyHint === true ? 'read' : 'write';
    const guarded: Handler = (...params) => {
      const refusal = limiter.take(context.credentials.appleId, kind);
      if (refusal === undefined) return handler(...params);
      context.logger.warn('tool call rate limited', {
        tool: name,
        kind,
        limit: refusal.limit,
        windowSeconds: refusal.windowMs / 1000,
      });
      return errorResult(callRefusalMessage(name, refusal));
    };
    return register(name, config as never, guarded as never);
  };
  server.registerTool = limited as typeof server.registerTool;
}
