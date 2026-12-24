import { NodeStreamableHTTPServerTransport, toNodeHandler } from '@modelcontextprotocol/node';
import {
  classifyInboundRequest,
  createMcpHandler,
  type McpServer,
  ProtocolError,
  ProtocolErrorCode,
} from '@modelcontextprotocol/server';
import type { Request, Response } from 'express';
import type { Logger } from '../util/logger.js';

/**
 * Answer one authenticated `POST /mcp`, in whichever protocol the client speaks: 2026-07-28, where
 * every request describes itself, or the earlier revisions that start with `initialize`. Both get
 * a server of their own from `createServer`, and plain JSON back.
 *
 * `createMcpHandler` could serve both, but it answers older clients with an SSE stream whatever
 * its `responseMode`, so they keep the transport they have always had.
 */
export async function serveMcp(
  req: Request,
  res: Response,
  createServer: () => McpServer,
  logger: Logger,
): Promise<void> {
  if (isEarlierProtocol(req)) {
    await serveEarlierProtocol(req, res, createServer());
    return;
  }

  // The SDK would hold this open as a stream for as long as the client likes. Nothing here ever
  // notifies, and an open stream outlives the token check and holds a sign-in attempt's place.
  const refused = subscriptionRequestId(req.body);
  if (refused !== undefined) {
    res.status(404).json({
      jsonrpc: '2.0',
      error: { code: ProtocolErrorCode.MethodNotFound, message: 'Method not found' },
      id: refused,
    });
    return;
  }

  const handler = createMcpHandler(createServer, {
    legacy: 'reject',
    responseMode: 'json',
    logger: {},
    onerror: (error) => logger.warn('mcp request error', errorLabels(error)),
  });
  await toNodeHandler(handler, {
    onerror: (error) => logger.error('mcp request failed', errorLabels(error)),
  })(req, res, req.body);
}

function isEarlierProtocol(req: Request): boolean {
  const body: unknown = req.body;
  // No JSON body: the earlier transport has the right errors for that (415, parse error).
  if (body === undefined) return true;
  const { kind } = classifyInboundRequest({
    httpMethod: req.method,
    protocolVersionHeader: req.get('mcp-protocol-version'),
    mcpMethodHeader: req.get('mcp-method'),
    mcpNameHeader: req.get('mcp-name'),
    body,
  });
  return kind === 'legacy';
}

async function serveEarlierProtocol(req: Request, res: Response, server: McpServer): Promise<void> {
  const transport = new NodeStreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: true,
  });
  res.on('close', () => {
    void transport.close();
    void server.close();
  });
  await server.connect(transport);
  await transport.handleRequest(req, res, req.body);
}

/** The id of a `subscriptions/listen` request, or undefined for anything else. */
function subscriptionRequestId(body: unknown): string | number | undefined {
  if (typeof body !== 'object' || body === null) return undefined;
  const { method, id } = body as { method?: unknown; id?: unknown };
  if (method !== 'subscriptions/listen') return undefined;
  return typeof id === 'string' || typeof id === 'number' ? id : undefined;
}

/** The SDK's error messages quote the request's headers and body, so log only what kind it was. */
function errorLabels(error: Error): { error: string; code?: number } {
  return error instanceof ProtocolError
    ? { error: error.name, code: error.code }
    : { error: error.name };
}
