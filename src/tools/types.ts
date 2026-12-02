import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import type { ToolContext } from '../mcp/context.js';

/**
 * A group of related tools (mail, calendar, ...). `register` is called once per request with that
 * request's context, so handlers can close over `context.credentials`.
 *
 * v1 is read-only: register tools with `annotations: { readOnlyHint: true }` and never expose
 * anything that sends, moves, deletes or edits.
 */
export interface ToolModule {
  readonly name: string;
  register(server: McpServer, context: ToolContext): void;
}
