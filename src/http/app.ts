import { randomUUID } from 'node:crypto';
import { hostHeaderValidation } from '@modelcontextprotocol/sdk/server/middleware/hostHeaderValidation.js';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import express, {
  type ErrorRequestHandler,
  type Express,
  type Request,
  type Response,
} from 'express';
import { ToolCallLimiter } from '../auth/callLimiter.js';
import { type AuthLocals, mcpAuth, sendJsonRpcError } from '../auth/middleware.js';
import { FailedAuthLimiter } from '../auth/rateLimiter.js';
import type { Config } from '../config.js';
import type { ToolContext } from '../mcp/context.js';
import { createMcpServer } from '../mcp/server.js';
import { createOAuthServer } from '../oauth/router.js';
import { imapCredentialVerifier, type CredentialVerifier } from '../oauth/verify.js';
import { defaultToolModules, type ToolModule } from '../tools/index.js';
import type { Logger } from '../util/logger.js';
import { SERVER_VERSION } from '../version.js';
import { WriteConfirmer } from '../write/confirm.js';

const minute = 60_000;
const hour = 60 * minute;

/**
 * Sign-in page attempts per Apple ID, from any IP. Well above what a person needs; signed-in apps
 * don't count against it and keep working when it's reached.
 */
const LOGIN_LIMITS = [
  { limit: 10, windowMs: minute },
  { limit: 60, windowMs: hour },
];

export interface AppDependencies {
  logger: Logger;
  toolModules?: readonly ToolModule[];
  limiter?: FailedAuthLimiter;
  /** Checks Apple credentials at OAuth sign-in and refresh. Defaults to an IMAP login. */
  verifier?: CredentialVerifier;
  /** Clock for OAuth token expiry, injectable for tests. */
  now?: () => number;
  /** Per-account tool call limits. Defaults to one built from the config. */
  callLimiter?: ToolCallLimiter;
  /** Issues and checks write tools' confirm tokens. Defaults to one keyed from OAUTH_TOKEN_KEY. */
  confirmer?: WriteConfirmer;
}

export function createApp(config: Config, deps: AppDependencies): Express {
  const { logger } = deps;
  const toolModules = deps.toolModules ?? defaultToolModules;
  const limiter =
    deps.limiter ??
    new FailedAuthLimiter({ limit: config.authFailureLimit, windowMs: config.authFailureWindowMs });

  const { callLimits } = config;
  const callLimiter =
    deps.callLimiter ??
    new ToolCallLimiter({
      read: [
        { limit: callLimits.readsPerMinute, windowMs: minute },
        { limit: callLimits.readsPerHour, windowMs: hour },
      ],
      write: [
        { limit: callLimits.writesPerMinute, windowMs: minute },
        { limit: callLimits.writesPerHour, windowMs: hour },
      ],
      login: LOGIN_LIMITS,
    });

  // Keyed from the OAuth key when there is one, so confirm tokens survive a restart; otherwise
  // random per process.
  const confirmer =
    deps.confirmer ?? new WriteConfirmer({ rootKey: config.oauth?.tokenKey, now: deps.now });

  const app = express();
  app.disable('x-powered-by');
  // Who may set X-Forwarded-For: a proxy on this machine by default, or N hops (TRUST_PROXY=1
  // behind Azure App Service's front end).
  app.set('trust proxy', config.trustProxy);

  // Request log: method, path, status, timing, IP. Never headers or bodies.
  app.use((req, res, next) => {
    const started = process.hrtime.bigint();
    res.on('finish', () => {
      logger.info('request', {
        method: req.method,
        // originalUrl: req.path is rewritten by routers. Drop the query string.
        path: req.originalUrl.split('?')[0],
        status: res.statusCode,
        ms: Number((process.hrtime.bigint() - started) / 1_000_000n),
        ip: req.ip,
      });
    });
    next();
  });

  app.get('/healthz', (_req, res) => {
    res.json({ status: 'ok', version: SERVER_VERSION });
  });

  const oauth =
    config.oauth === undefined
      ? undefined
      : createOAuthServer({
          config: config.oauth,
          allowedAppleIds: config.allowedAppleIds,
          limiter,
          callLimiter,
          verifier: deps.verifier ?? imapCredentialVerifier(),
          logger,
          now: deps.now,
        });
  if (oauth !== undefined) app.use(oauth.router);

  const mcp = express.Router();
  if (config.allowedHosts.length > 0) {
    mcp.use(hostHeaderValidation([...config.allowedHosts]));
  }
  mcp.post(
    '/',
    mcpAuth({
      limiter,
      allowedAppleIds: config.allowedAppleIds,
      logger,
      bearer:
        oauth === undefined
          ? undefined
          : {
              credentialsFor: (token) => oauth.provider.credentialsForAccessToken(token),
              clientFor: (token) => oauth.provider.clientForAccessToken(token),
              resourceMetadataUrl: oauth.resourceMetadataUrl,
            },
    }),
    express.json({ limit: '1mb' }),
    async (req: Request, res: Response<unknown, AuthLocals>) => {
      const requestLogger = logger.child({ requestId: randomUUID() });
      const { credentials, clientKey, scheme, client } = res.locals;
      const context: ToolContext = {
        credentials,
        logger: requestLogger,
        reportAuthFailure: () => {
          requestLogger.warn('upstream auth failure reported', { ip: clientKey, scheme });
          // A bearer token only holds a password iCloud accepted at sign-in, so a rejection now
          // means it was revoked, not guessed. Don't lock out Claude's shared IPs over it; the
          // next token refresh re-checks the password and fails with invalid_grant.
          if (scheme === 'basic') limiter.recordFailure(clientKey);
        },
        confirmations: confirmer.forAccount(credentials.appleId),
        client,
      };

      // Stateless: a fresh server + transport per request, so credentials never outlive it.
      const server = createMcpServer(context, toolModules, {
        limiter: callLimiter,
        // The request's own place is given up when its connection closes, which can be before a
        // tool has heard back from iCloud.
        onToolCall: scheme === 'basic' ? () => limiter.hold(clientKey, credentials) : undefined,
      });
      const transport = new StreamableHTTPServerTransport({
        sessionIdGenerator: undefined,
        enableJsonResponse: true,
      });
      res.on('close', () => {
        void transport.close();
        void server.close();
      });

      try {
        await server.connect(transport);
        await transport.handleRequest(req, res, req.body);
      } catch (error) {
        requestLogger.error('mcp request failed', { error });
        if (!res.headersSent) sendJsonRpcError(res, 500, -32603, 'Internal server error');
      }
    },
  );
  mcp.all('/', (_req, res) => {
    // Stateless server: no standalone SSE stream (GET) and no sessions to end (DELETE).
    res.setHeader('Allow', 'POST');
    sendJsonRpcError(res, 405, -32000, 'Method not allowed');
  });
  app.use('/mcp', mcp);

  app.use((_req, res) => {
    res.status(404).json({ error: 'Not found' });
  });

  const onError: ErrorRequestHandler = (error: unknown, _req, res, _next) => {
    const status = httpStatusOf(error);
    if (status === 400 || status === 413) {
      sendJsonRpcError(res, status, -32700, status === 413 ? 'Request too large' : 'Parse error');
      return;
    }
    logger.error('unhandled error', { error });
    if (!res.headersSent) sendJsonRpcError(res, 500, -32603, 'Internal server error');
  };
  app.use(onError);

  return app;
}

function httpStatusOf(error: unknown): number | undefined {
  if (typeof error === 'object' && error !== null && 'status' in error) {
    if (typeof error.status === 'number') return error.status;
  }
  return undefined;
}
