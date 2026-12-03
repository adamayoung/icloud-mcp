import { z } from 'zod';

const csv = z
  .string()
  .optional()
  .transform((value) =>
    (value ?? '')
      .split(',')
      .map((item) => item.trim())
      .filter((item) => item.length > 0),
  );

const EnvSchema = z.object({
  HOST: z.string().min(1).default('0.0.0.0'),
  PORT: z.coerce.number().int().min(1).max(65535).default(3000),
  LOG_LEVEL: z.enum(['debug', 'info', 'warn', 'error', 'silent']).default('info'),
  ALLOWED_HOSTS: csv,
  ALLOWED_APPLE_IDS: csv,
  AUTH_FAILURE_LIMIT: z.coerce.number().int().min(1).default(10),
  AUTH_FAILURE_WINDOW_SECONDS: z.coerce.number().int().min(1).default(900),
  // Express `trust proxy`: 'loopback' (a proxy on this machine) or a hop count (e.g. 1 behind
  // Azure App Service's front end). Decides whether X-Forwarded-For sets the client IP.
  TRUST_PROXY: z
    .union([z.literal('loopback'), z.coerce.number().int().min(0).max(10)])
    .default('loopback'),
});

export interface Config {
  readonly host: string;
  readonly port: number;
  readonly logLevel: 'debug' | 'info' | 'warn' | 'error' | 'silent';
  /** Host header values accepted on /mcp. Empty disables DNS rebinding protection. */
  readonly allowedHosts: readonly string[];
  /** Lower-cased Apple IDs allowed to call the server. Empty allows any. */
  readonly allowedAppleIds: readonly string[];
  readonly authFailureLimit: number;
  readonly authFailureWindowMs: number;
  /** Express `trust proxy` setting: 'loopback' or the number of trusted proxy hops. */
  readonly trustProxy: 'loopback' | number;
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  // Treat empty strings as unset so `PORT=` in a .env file falls back to the default.
  const cleaned = Object.fromEntries(Object.entries(env).filter(([, value]) => value !== ''));
  const parsed = EnvSchema.safeParse(cleaned);
  if (!parsed.success) {
    const issues = parsed.error.issues
      .map((issue) => `${issue.path.join('.')}: ${issue.message}`)
      .join('; ');
    throw new Error(`Invalid configuration: ${issues}`);
  }
  const e = parsed.data;
  return {
    host: e.HOST,
    port: e.PORT,
    logLevel: e.LOG_LEVEL,
    allowedHosts: e.ALLOWED_HOSTS,
    allowedAppleIds: e.ALLOWED_APPLE_IDS.map((id) => id.toLowerCase()),
    authFailureLimit: e.AUTH_FAILURE_LIMIT,
    authFailureWindowMs: e.AUTH_FAILURE_WINDOW_SECONDS * 1000,
    trustProxy: e.TRUST_PROXY,
  };
}
