import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { defaultToolModules, type ToolModule } from '../tools/index.js';
import { SERVER_NAME, SERVER_VERSION } from '../version.js';
import type { ToolContext } from './context.js';

export const SERVER_INSTRUCTIONS =
  'Read-only access to the iCloud Mail, Calendar and Contacts of the Apple ID in the request credentials. ' +
  'No tool can send, move, delete or change anything. To follow new mail and calendar changes, ' +
  'call account_list_changes and pass back the cursor it returns.';

/** Build an MCP server bound to one request's context, with every tool module registered. */
export function createMcpServer(
  context: ToolContext,
  modules: readonly ToolModule[] = defaultToolModules,
): McpServer {
  const server = new McpServer(
    { name: SERVER_NAME, version: SERVER_VERSION },
    { instructions: SERVER_INSTRUCTIONS },
  );
  for (const module of modules) {
    module.register(server, context);
  }
  return server;
}
