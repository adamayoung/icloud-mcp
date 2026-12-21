import { metadataHandler } from '@modelcontextprotocol/sdk/server/auth/handlers/metadata.js';
import {
  createOAuthMetadata,
  mcpAuthRouter,
} from '@modelcontextprotocol/sdk/server/auth/router.js';
import express, { type Request, type RequestHandler, type Response, Router } from 'express';
import { z } from 'zod';
import type { ToolCallLimiter } from '../auth/callLimiter.js';
import { AppleCredentials } from '../auth/credentials.js';
import { clientKey } from '../auth/middleware.js';
import type { FailedAuthLimiter } from '../auth/rateLimiter.js';
import type { OAuthConfig } from '../config.js';
import type { Logger } from '../util/logger.js';
import { sendLoginPage, sendMessagePage } from './loginPage.js';
import { ICloudOAuthProvider, MAX_SEALED_REQUEST_LENGTH } from './provider.js';
import { TokenSealer } from './sealer.js';
import type { CredentialVerifier } from './verify.js';

export interface OAuthServer {
  /** Mount at the app root: metadata, /register, /authorize, /login and /token. */
  router: Router;
  provider: ICloudOAuthProvider;
  /** URL of the RFC 9728 protected resource metadata, for `WWW-Authenticate` on /mcp. */
  resourceMetadataUrl: string;
}

export interface OAuthServerOptions {
  config: OAuthConfig;
  allowedAppleIds: readonly string[];
  limiter: FailedAuthLimiter;
  /** Caps sign-in attempts per Apple ID. */
  callLimiter: ToolCallLimiter;
  verifier: CredentialVerifier;
  logger: Logger;
  now?: () => number;
}

const LoginForm = z.object({
  request: z.string().min(1).max(MAX_SEALED_REQUEST_LENGTH),
  apple_id: z.string().max(320).default(''),
  app_password: z.string().max(128).default(''),
});

/**
 * The server's own OAuth 2.1 authorization server, so Claude.ai, Desktop and mobile (which only
 * speak OAuth to custom connectors) can use it. The user signs in with their Apple ID and an
 * app-specific password on our page; we check them with iCloud and hand Claude sealed tokens that
 * carry them. The MCP SDK's router supplies the standard endpoints and metadata.
 */
export function createOAuthServer(options: OAuthServerOptions): OAuthServer {
  const { config, allowedAppleIds, limiter, callLimiter, verifier, logger } = options;
  const issuer = new URL(config.publicUrl.origin);
  const resource = new URL('/mcp', issuer);

  const provider = new ICloudOAuthProvider({
    sealer: new TokenSealer(config.tokenKey),
    resource,
    redirectUris: config.redirectUris,
    verifier,
    logger,
    accessTokenTtlSeconds: config.accessTokenTtlSeconds,
    refreshTokenTtlSeconds: config.refreshTokenTtlSeconds,
    now: options.now,
  });

  // express-rate-limit, keyed the same way as our own limiter (App Service appends ports to IPs).
  const rateLimit = (limit: number) => ({
    limit,
    windowMs: 15 * 60 * 1000,
    keyGenerator: (req: Request) => clientKey(req),
    validate: false,
  });

  const metadata = createOAuthMetadata({ provider, issuerUrl: issuer });

  const router = Router();
  // RFC 9207: we send `iss` on every authorization response (see withIssuer), and say so. ChatGPT
  // only uses its stable callback URL for servers that do. Served ahead of the SDK's copy.
  router.use(
    '/.well-known/oauth-authorization-server',
    metadataHandler({ ...metadata, authorization_response_iss_parameter_supported: true }),
  );
  router.use('/authorize', withIssuer(issuer.href));
  router.use('/token', basicClientAuth);
  router.post(
    '/login',
    express.urlencoded({ extended: false, limit: '64kb' }),
    loginHandler({
      provider,
      allowedAppleIds,
      limiter,
      callLimiter,
      verifier,
      logger,
      issuer: issuer.href,
    }),
  );
  router.use(
    mcpAuthRouter({
      provider,
      issuerUrl: issuer,
      resourceServerUrl: resource,
      resourceName: 'iCloud Mail, Calendar and Contacts',
      authorizationOptions: { rateLimit: rateLimit(100) },
      tokenOptions: { rateLimit: rateLimit(100) },
      clientRegistrationOptions: { rateLimit: rateLimit(30), clientIdGeneration: false },
    }),
  );
  // Clients that ignore the WWW-Authenticate pointer probe the root path too.
  router.use(
    '/.well-known/oauth-protected-resource',
    metadataHandler({
      resource: resource.href,
      authorization_servers: [metadata.issuer],
      resource_name: 'iCloud Mail, Calendar and Contacts',
    }),
  );

  return {
    router,
    provider,
    resourceMetadataUrl: new URL('/.well-known/oauth-protected-resource/mcp', issuer).href,
  };
}

/**
 * The SDK's /authorize sends error redirects without `iss`. RFC 9207 wants it on every response,
 * so add it to any redirect that lacks it.
 */
function withIssuer(issuer: string): RequestHandler {
  return (_req, res, next) => {
    const redirect = res.redirect.bind(res) as (status: number, url: string) => void;
    res.redirect = ((status: number, url: string) => {
      if (URL.canParse(url)) {
        const target = new URL(url);
        if (!target.searchParams.has('iss')) target.searchParams.set('iss', issuer);
        url = target.href;
      }
      redirect(status, url);
    }) as Response['redirect'];
    next();
  };
}

/**
 * Accept `client_secret_basic`-style client authentication at /token. Our clients are public, so
 * there is no secret to check, but some clients put the client_id in a Basic header rather than
 * the form body, where the SDK looks for it. Copy it across.
 */
const basicClientAuth: RequestHandler = (req, res, next) => {
  express.urlencoded({ extended: false, limit: '64kb' })(req, res, (error?: unknown) => {
    if (error !== undefined) {
      next(error);
      return;
    }
    const match = /^Basic[ \t]+([A-Za-z0-9+/]+={0,2})[ \t]*$/i.exec(
      req.headers.authorization ?? '',
    );
    const body: unknown = req.body;
    if (match?.[1] !== undefined && typeof body === 'object' && body !== null) {
      const decoded = Buffer.from(match[1], 'base64').toString('utf8');
      let clientId = '';
      try {
        clientId = decodeURIComponent(decoded.slice(0, Math.max(decoded.indexOf(':'), 0)));
      } catch {
        // Malformed escapes: leave the body alone and let the SDK reject the request.
      }
      const form = body as Record<string, unknown>;
      if (clientId !== '' && form.client_id === undefined) form.client_id = clientId;
    }
    next();
  });
};

interface LoginDeps {
  provider: ICloudOAuthProvider;
  allowedAppleIds: readonly string[];
  limiter: FailedAuthLimiter;
  callLimiter: ToolCallLimiter;
  verifier: CredentialVerifier;
  logger: Logger;
  issuer: string;
}

/** POST /login: the sign-in form. Checks the Apple ID with iCloud, then redirects with a code. */
function loginHandler(deps: LoginDeps): RequestHandler {
  const { provider, allowedAppleIds, limiter, callLimiter, verifier, logger, issuer } = deps;

  return async (req: Request, res: Response) => {
    const key = clientKey(req);
    const tooMany = (retryAfterMs: number, scope: 'ip' | 'account') => {
      logger.warn('oauth login rate limited', { ip: key, scope });
      res.setHeader('Retry-After', String(Math.ceil(retryAfterMs / 1000)));
      sendMessagePage(res, 429, 'Too many attempts', 'Wait a few minutes, then try again.');
    };
    const retryAfterMs = limiter.retryAfterMs(key);
    if (retryAfterMs > 0) {
      tooMany(retryAfterMs, 'ip');
      return;
    }

    const form = LoginForm.safeParse(req.body);
    const request = form.success ? provider.openRequest(form.data.request) : undefined;
    if (!form.success || request === undefined) {
      sendMessagePage(
        res,
        400,
        'Sign-in link expired',
        'Go back to the app you were connecting and start again.',
      );
      return;
    }

    const appleId = form.data.apple_id.trim();
    const password = form.data.app_password.replace(/\s+/g, '');
    const retry = (status: number, error: string) =>
      sendLoginPage(res, status, {
        request: form.data.request,
        redirectUri: request.r,
        clientName: request.n,
        appleId,
        error,
      });

    if (appleId === '' || password === '') {
      retry(400, 'Enter your Apple ID and an app-specific password.');
      return;
    }
    if (allowedAppleIds.length > 0 && !allowedAppleIds.includes(appleId.toLowerCase())) {
      limiter.recordFailure(key);
      logger.warn('oauth login rejected', { ip: key, reason: 'apple_id_not_allowed' });
      retry(403, "This Apple ID isn't allowed on this server.");
      return;
    }

    const credentials = new AppleCredentials(appleId, password);
    // Counts as a possible failure until iCloud answers.
    const attempt = limiter.begin(key, credentials);
    if (!attempt.allowed) {
      tooMany(attempt.retryAfterMs, 'ip');
      return;
    }
    let verdict: 'ok' | 'rejected';
    try {
      const refusal = callLimiter.take(appleId, 'login');
      if (refusal !== undefined) {
        tooMany(refusal.retryAfterMs, 'account');
        return;
      }
      verdict = await verifier(credentials);
      if (verdict === 'rejected') limiter.recordFailure(key);
    } catch (error) {
      logger.error('oauth login could not reach iCloud', { error });
      retry(502, "Couldn't reach iCloud to check your password. Try again in a moment.");
      return;
    } finally {
      attempt.release();
    }
    if (verdict === 'rejected') {
      logger.warn('oauth login rejected', { ip: key, reason: 'icloud_rejected' });
      retry(401, "iCloud didn't accept that Apple ID and app-specific password.");
      return;
    }

    logger.info('oauth login', { ip: key });
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.redirect(303, provider.issueCode(request, credentials, issuer));
  };
}
