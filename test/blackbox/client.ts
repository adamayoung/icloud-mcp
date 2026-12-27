import { Client, StreamableHTTPClientTransport } from '@modelcontextprotocol/client';
import { APPLE_ID, PASSWORD } from './icloud.js';

export const basic = (appleId = APPLE_ID, password = PASSWORD) =>
  `Basic ${Buffer.from(`${appleId}:${password}`).toString('base64')}`;

export interface ToolAnswer {
  isError: boolean;
  /** The text the model reads: parsed when it is JSON, which successful results are. */
  result: Record<string, unknown>;
  text: string;
}

/** The SDK's own client, signed in to the server at `url`. */
export async function connect(
  url: string,
  authorization = basic(),
  mode: 'auto' | 'legacy' = 'auto',
) {
  const client = new Client(
    { name: 'blackbox', version: '0.0.0' },
    { versionNegotiation: { mode } },
  );
  await client.connect(
    new StreamableHTTPClientTransport(new URL('/mcp', url), {
      requestInit: { headers: { Authorization: authorization } },
    }),
  );
  const call = async (name: string, args: Record<string, unknown> = {}): Promise<ToolAnswer> => {
    const answer = await client.callTool({ name, arguments: args });
    const [first] = answer.content as { type: string; text?: string }[];
    const text = first?.text ?? '';
    const isError = answer.isError === true;
    return {
      isError,
      text,
      result: isError ? {} : ((answer.structuredContent ?? {}) as Record<string, unknown>),
    };
  };
  return { client, call };
}

/** A raw JSON-RPC request in the 2025-11-25 protocol, for what the SDK's client would hide. */
export function post(
  url: string,
  body: unknown,
  headers: Record<string, string> = { Authorization: basic() },
) {
  return fetch(new URL('/mcp', url), {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Accept: 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-11-25',
      ...headers,
    },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });
}
