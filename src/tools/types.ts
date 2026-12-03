import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import type { ToolContext } from '../mcp/context.js';

/**
 * A group of related tools (mail, calendar, ...). `register` is called once per request with that
 * request's context, so handlers can close over `context.credentials`.
 *
 * Read tools use `readOnlyHint: true`. Tools that change anything must go through `confirmWrite`
 * (`./write.ts`) so nothing changes without a previewed, confirmed second call.
 */
export interface ToolModule {
  readonly name: string;
  register(server: McpServer, context: ToolContext): void;
}
