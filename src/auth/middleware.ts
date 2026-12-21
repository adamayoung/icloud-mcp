import type { NextFunction, Request, RequestHandler, Response } from 'express';
import type { CallerClient } from '../audit/audit.js';
import type { Logger } from '../util/logger.js';
import { type AppleCredentials, parseBasicAuthorization } from './credentials.js';
import type { FailedAuthLimiter } from './rateLimiter.js';

export const AUTH_REALM = 'icloud-mcp';

/** Per-request values set by `mcpAuth` on `res.locals`. */
export interface AuthLocals {
  credentials: AppleCredentials;
  clientKey: string;
  /** `bearer` when the credentials came from an OAuth access token we issued. */
  scheme: 'basic' | 'bearer';
  /** Who is calling, for the audit log. */
  client: CallerClient;
}

/** OAuth bearer support for /mcp, present when the OAuth server is on. */
export interface BearerAuth {
  /** Credentials sealed in a valid access token, or undefined. */
  credentialsFor(token: string): AppleCredentials | undefined;
  /** The OAuth client a valid access token was issued to (fingerprint and name). */
  clientFor?(token: string): { id: string; name?: string } | undefined;
  /** RFC 9728 metadata URL that `WWW-Authenticate` points clients at. */
  resourceMetadataUrl: string;
}

export interface McpAuthOptions {
  limiter: FailedAuthLimiter;
  /** Lower-cased Apple IDs allowed. Empty allows any. */
  allowedAppleIds: readonly string[];
  logger: Logger;
  bearer?: BearerAuth;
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
 * Express middleware that puts the caller's Apple credentials on `res.locals` for this request
 * only. They come from HTTP Basic (Claude Code and other clients that send headers) or, when OAuth
 * is on, from a bearer access token this server issued (Claude.ai, Desktop, mobile). Runs before
 * the body is parsed, so unauthenticated requests cost almost nothing.
 */
export function mcpAuth(options: McpAuthOptions): RequestHandler {
  const { limiter, allowedAppleIds, logger, bearer } = options;

  const challenge = (res: Response, error?: string) => {
    if (bearer === undefined) {
      res.setHeader('WWW-Authenticate', `Basic realm="${AUTH_REALM}", charset="UTF-8"`);
    } else {
      const detail = error === undefined ? '' : `error="${error}", `;
      res.setHeader(
        'WWW-Authenticate',
        `Bearer ${detail}resource_metadata="${bearer.resourceMetadataUrl}"`,
      );
    }
    sendJsonRpcError(res, 401, -32001, 'Authentication required');
  };

  const tooMany = (res: Response, key: string, retryAfterMs: number) => {
    logger.warn('auth rate limited', { ip: key });
    res.setHeader('Retry-After', String(Math.ceil(retryAfterMs / 1000)));
    sendJsonRpcError(res, 429, -32029, 'Too many failed authentication attempts');
  };

  const allowed = (credentials: AppleCredentials) =>
    allowedAppleIds.length === 0 || allowedAppleIds.includes(credentials.appleId.toLowerCase());

  return (req: Request, res: Response, next: NextFunction) => {
    const key = clientKey(req);
    const header = req.headers.authorization;

    // Bearer tokens are sealed with the server key and only ever hold credentials iCloud already
    // accepted, so there's nothing to guess and no rate limit to apply (all Claude.ai traffic
    // shares Anthropic's IPs, which a password limiter would only lock out).
    const bearerToken = bearer === undefined ? undefined : parseBearer(header);
    if (bearer !== undefined && bearerToken !== undefined) {
      const credentials = bearer.credentialsFor(bearerToken);
      if (credentials === undefined) {
        logger.info('auth rejected', { ip: key, reason: 'invalid_token' });
        challenge(res, 'invalid_token');
        return;
      }
      if (!allowed(credentials)) {
        logger.warn('auth rejected', { ip: key, reason: 'apple_id_not_allowed' });
        sendJsonRpcError(res, 403, -32003, 'This Apple ID is not allowed on this server');
        return;
      }
      const oauthClient = bearer.clientFor?.(bearerToken);
      const locals: AuthLocals = {
        credentials,
        clientKey: key,
        scheme: 'bearer',
        client: { auth: 'oauth', ...oauthClient },
      };
      Object.assign(res.locals, locals);
      next();
      return;
    }

    const retryAfterMs = limiter.retryAfterMs(key);
    if (retryAfterMs > 0) {
      tooMany(res, key, retryAfterMs);
      return;
    }

    const parsed = parseBasicAuthorization(header);
    if (!parsed.ok) {
      // A missing header is what well-behaved clients send before they know auth is needed, so
      // only count malformed attempts as failures.
      if (parsed.reason === 'malformed') limiter.recordFailure(key);
      logger.info('auth rejected', { ip: key, reason: parsed.reason });
      challenge(res);
      return;
    }

    const { credentials } = parsed;
    if (!allowed(credentials)) {
      limiter.recordFailure(key);
      logger.warn('auth rejected', { ip: key, reason: 'apple_id_not_allowed' });
      sendJsonRpcError(res, 403, -32003, 'This Apple ID is not allowed on this server');
      return;
    }

    // Only iCloud can say whether the password is right, so it counts as a possible failure until
    // the response is done.
    const attempt = limiter.begin(key, credentials);
    if (!attempt.allowed) {
      tooMany(res, key, attempt.retryAfterMs);
      return;
    }
    res.once('close', attempt.release);

    const locals: AuthLocals = {
      credentials,
      clientKey: key,
      scheme: 'basic',
      client: { auth: 'basic' },
    };
    Object.assign(res.locals, locals);
    next();
  };
}

function parseBearer(header: string | undefined): string | undefined {
  return /^Bearer[ \t]+([A-Za-z0-9._~+/-]+=*)[ \t]*$/i.exec(header?.trim() ?? '')?.[1];
}

export function sendJsonRpcError(res: Response, status: number, code: number, message: string) {
  res.status(status).json({ jsonrpc: '2.0', error: { code, message }, id: null });
}
