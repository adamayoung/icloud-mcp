import type { NextFunction, Request, RequestHandler, Response } from 'express';
import type { Logger } from '../util/logger.js';
import { type AppleCredentials, parseBasicAuthorization } from './credentials.js';
import type { FailedAuthLimiter } from './rateLimiter.js';

export const AUTH_REALM = 'icloud-mcp';

/** Per-request values set by `basicAuth` on `res.locals`. */
export interface AuthLocals {
  credentials: AppleCredentials;
  clientKey: string;
}

export interface BasicAuthOptions {
  limiter: FailedAuthLimiter;
  /** Lower-cased Apple IDs allowed. Empty allows any. */
  allowedAppleIds: readonly string[];
  logger: Logger;
}

/** Key used for rate limiting. `trust proxy` decides whether X-Forwarded-For is honoured. */
export function clientKey(req: Request): string {
  return stripPort(req.ip ?? req.socket.remoteAddress ?? 'unknown');
}

/**
 * Azure App Service's front end writes X-Forwarded-For as `ip:port`, and the port changes per
 * connection. Drop it so every request from one client shares a rate-limit bucket.
 */
export function stripPort(address: string): string {
  const ipv4 = /^(\d{1,3}(?:\.\d{1,3}){3}):\d+$/.exec(address)?.[1];
  if (ipv4 !== undefined) return ipv4;
  const ipv6 = /^\[([^\]]+)\](?::\d+)?$/.exec(address)?.[1];
  return ipv6 ?? address;
}

/**
 * Express middleware that extracts the caller's Apple credentials from HTTP Basic auth and puts
 * them on `res.locals` for this request only. Runs before the body is parsed, so unauthenticated
 * requests cost almost nothing.
 */
export function basicAuth(options: BasicAuthOptions): RequestHandler {
  const { limiter, allowedAppleIds, logger } = options;

  return (req: Request, res: Response, next: NextFunction) => {
    const key = clientKey(req);

    const retryAfterMs = limiter.retryAfterMs(key);
    if (retryAfterMs > 0) {
      logger.warn('auth rate limited', { ip: key });
      res.setHeader('Retry-After', String(Math.ceil(retryAfterMs / 1000)));
      sendJsonRpcError(res, 429, -32029, 'Too many failed authentication attempts');
      return;
    }

    const parsed = parseBasicAuthorization(req.headers.authorization);
    if (!parsed.ok) {
      // A missing header is what well-behaved clients send before they know auth is needed, so
      // only count malformed attempts as failures.
      if (parsed.reason === 'malformed') limiter.recordFailure(key);
      logger.info('auth rejected', { ip: key, reason: parsed.reason });
      res.setHeader('WWW-Authenticate', `Basic realm="${AUTH_REALM}", charset="UTF-8"`);
      sendJsonRpcError(res, 401, -32001, 'Authentication required');
      return;
    }

    const { credentials } = parsed;
    if (
      allowedAppleIds.length > 0 &&
      !allowedAppleIds.includes(credentials.appleId.toLowerCase())
    ) {
      limiter.recordFailure(key);
      logger.warn('auth rejected', { ip: key, reason: 'apple_id_not_allowed' });
      sendJsonRpcError(res, 403, -32003, 'This Apple ID is not allowed on this server');
      return;
    }

    const locals: AuthLocals = { credentials, clientKey: key };
    Object.assign(res.locals, locals);
    next();
  };
}

export function sendJsonRpcError(res: Response, status: number, code: number, message: string) {
  res.status(status).json({ jsonrpc: '2.0', error: { code, message }, id: null });
}
