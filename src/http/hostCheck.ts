import { validateHostHeader } from '@modelcontextprotocol/server';
import type { RequestHandler } from 'express';
import { sendJsonRpcError } from '../auth/middleware.js';

/** Refuse requests whose Host header isn't on the list (DNS rebinding). Ports are ignored. */
export function hostCheck(allowedHosts: readonly string[]): RequestHandler {
  const hostnames = [...allowedHosts];
  return (req, res, next) => {
    const result = validateHostHeader(req.headers.host, hostnames);
    if (!result.ok) {
      sendJsonRpcError(res, 403, -32000, result.message);
      return;
    }
    next();
  };
}
