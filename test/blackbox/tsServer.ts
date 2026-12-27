import { loadConfig } from '../../src/config.js';
import { createApp } from '../../src/http/app.js';
import { createAccountTools } from '../../src/tools/account/index.js';
import { createCalendarTools } from '../../src/tools/calendar/index.js';
import { createContactsTools } from '../../src/tools/contacts/index.js';
import { mailTools } from '../../src/tools/mail/index.js';
import { createLogger } from '../../src/util/logger.js';
import { ORIGINAL_HOST_HEADER } from './icloud.js';

/**
 * The TypeScript server as `src/index.ts` runs it, talking to the fake iCloud. It still thinks it
 * is calling `*.icloud.com` over HTTPS, so the rule about where credentials may go stays on: only
 * the last step, the connection itself, goes to ICLOUD_DAV_URL instead.
 */
const fake = process.env.ICLOUD_DAV_URL;
if (fake === undefined) throw new Error('Set ICLOUD_DAV_URL');

const toFake: typeof fetch = (input, init) => {
  const url = new URL(input instanceof Request ? input.url : input);
  const headers = new Headers(init?.headers);
  headers.set(ORIGINAL_HOST_HEADER, url.host);
  return fetch(new URL(url.pathname + url.search, fake), { ...init, headers });
};

const config = loadConfig();
const logger = createLogger({ level: config.logLevel });
const listening = createApp(config, {
  logger,
  toolModules: [
    mailTools,
    createCalendarTools({ fetch: toFake }),
    createContactsTools({ fetch: toFake }),
    createAccountTools({ fetch: toFake }),
  ],
}).listen(config.port, config.host);

// As in src/index.ts, which starts the real server as soon as it is imported.
process.on('SIGTERM', () => {
  listening.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 5_000).unref();
});
