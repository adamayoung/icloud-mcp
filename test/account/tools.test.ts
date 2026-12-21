import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { describe, expect, it, vi } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { createMcpServer } from '../../src/mcp/server.js';
import { decodeCursor, encodeCursor } from '../../src/tools/account/cursor.js';
import { createAccountTools } from '../../src/tools/account/index.js';
import type { ImapConnector } from '../../src/tools/mail/session.js';
import { createLogger } from '../../src/util/logger.js';
import {
  calendarsResponseWith,
  eventsResponse,
  fakeICloud,
  HOME,
  multistatus,
  xmlResponse,
  type Route,
} from '../calendar/fakeICloud.js';
import { singleEvent } from '../calendar/fixtures.js';
import { createFakeSession, message, type FakeMailbox } from '../mail/fakeSession.js';
import { WriteConfirmer } from '../../src/write/confirm.js';

const PASSWORD = 'abcd-efgh-ijkl-mnop';
const APPLE_ID = 'me@icloud.com';
const CONTACTS = 'https://contacts.icloud.com/';

const authFailed = () =>
  Promise.reject(Object.assign(new Error('Authentication failed'), { authenticationFailed: true }));

/** CardDAV discovery on contacts.icloud.com, for the dav diagnosis. */
const cardDav: Route = (req) => {
  if (req.url === CONTACTS) {
    return xmlResponse(
      multistatus(
        '<response><href>/</href><propstat><prop><current-user-principal><href>/123456/principal/</href></current-user-principal></prop><status>HTTP/1.1 200 OK</status></propstat></response>',
      ),
    );
  }
  if (req.url === `${CONTACTS}123456/principal/`) {
    return xmlResponse(
      multistatus(
        '<response><href>/123456/principal/</href><propstat><prop><addressbook-home-set xmlns="urn:ietf:params:xml:ns:carddav"><href xmlns="DAV:">https://p42-contacts.icloud.com:443/123456/carddavhome/</href></addressbook-home-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>',
      ),
    );
  }
  if (req.url === 'https://p42-contacts.icloud.com/123456/carddavhome/') {
    return xmlResponse(
      multistatus(
        '<response><href>/123456/carddavhome/</href><propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response><response><href>/123456/carddavhome/card/</href><propstat><prop><resourcetype><collection/><addressbook xmlns="urn:ietf:params:xml:ns:carddav"/></resourcetype><displayname>Contacts</displayname></prop><status>HTTP/1.1 200 OK</status></propstat></response>',
      ),
    );
  }
  if (req.url === 'https://p42-contacts.icloud.com/123456/carddavhome/card/') {
    return xmlResponse(
      multistatus(
        '<response><href>/123456/carddavhome/card/</href><propstat><prop><resourcetype><collection/><addressbook xmlns="urn:ietf:params:xml:ns:carddav"/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>' +
          ['a', 'b', 'c']
            .map(
              (n) =>
                `<response><href>/123456/carddavhome/card/${n}.vcf</href><propstat><prop><resourcetype/><getetag>"${n}"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
            )
            .join(''),
      ),
    );
  }
  return undefined;
};

async function connect(options: {
  mailboxes?: Record<string, FakeMailbox>;
  imap?: ImapConnector;
  routes?: Route[];
}) {
  const { session } = createFakeSession(options.mailboxes ?? {});
  const imap = vi.fn<ImapConnector>(options.imap ?? (() => Promise.resolve(session)));
  const { fetch, requests } = fakeICloud([...(options.routes ?? []), cardDav]);
  const lines: string[] = [];
  const reportAuthFailure = vi.fn();
  const server = createMcpServer(
    {
      credentials: new AppleCredentials(APPLE_ID, PASSWORD),
      logger: createLogger({ level: 'debug', sink: (l) => lines.push(l) }),
      reportAuthFailure,
      confirmations: new WriteConfirmer().forAccount('me@icloud.com'),
    },
    [createAccountTools({ connect: imap, fetch })],
  );
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  const client = new Client({ name: 'test', version: '0.0.0' });
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  const call = async (name: string, args: Record<string, unknown> = {}) =>
    (await client.callTool({ name, arguments: args })) as {
      isError?: boolean;
      structuredContent?: Record<string, unknown>;
      content: { type: string; text: string }[];
    };
  return { client, call, imap, session, requests, lines, reportAuthFailure };
}

const textOf = (result: { content: { text: string }[] }) => result.content[0]?.text ?? '';

/** The listing reports `tokens`; a sync-collection REPORT on home answers with `homeSync`. */
const calendarRoutes = (
  tokens: { home?: string; 'ABC-DEF'?: string },
  homeSync?: () => Response,
): Route[] => [
  (req) =>
    req.method === 'PROPFIND' && req.url === HOME
      ? xmlResponse(calendarsResponseWith(tokens))
      : undefined,
  (req) => {
    if (req.method !== 'REPORT' || req.url !== `${HOME}home/`) return undefined;
    if (req.body.includes('sync-collection')) return homeSync?.();
    return xmlResponse(eventsResponse({ '/123456/calendars/home/new.ics': singleEvent }));
  },
];

describe('account tools', () => {
  it('registers four read-only tools', async () => {
    const { client } = await connect({});
    const { tools } = await client.listTools();
    expect(tools.map((t) => t.name).sort()).toEqual([
      'account_diagnose_dav',
      'account_diagnose_mail',
      'account_get_identity',
      'account_list_changes',
    ]);
    for (const tool of tools) {
      expect(tool.annotations).toMatchObject({ readOnlyHint: true, destructiveHint: false });
    }
  });

  describe('account_list_changes', () => {
    it('sets a baseline on the first call without reading any mail or events', async () => {
      const { call, session, requests } = await connect({
        mailboxes: { INBOX: { messages: [message(1), message(2)], uidValidity: 77n } },
        routes: calendarRoutes({ home: 'h1', 'ABC-DEF': 'w1' }),
      });
      const result = await call('account_list_changes');

      expect(result.isError).toBeFalsy();
      expect(result.structuredContent).toMatchObject({
        baseline: true,
        since: null,
        mail: { newCount: 0, folders: [{ folder: 'INBOX', state: 'baseline', newCount: 0 }] },
        calendar: {
          changedCount: 0,
          removedCount: 0,
          calendars: [
            { calendarId: 'home', state: 'baseline' },
            { calendarId: 'ABC-DEF', state: 'baseline' },
          ],
          removedCalendars: [],
        },
      });
      const cursor = decodeCursor(result.structuredContent?.cursor as string);
      expect(cursor.mail).toEqual({ INBOX: { v: '77', n: 3 } });
      expect(cursor.cal).toEqual({ home: 'h1', 'ABC-DEF': 'w1' });
      expect(session.getMailboxLock).not.toHaveBeenCalled();
      expect(session.logout).toHaveBeenCalledTimes(1);
      expect(requests.filter((r) => r.method === 'REPORT')).toHaveLength(0);
    });

    it('reports new mail and calendar changes since the cursor', async () => {
      const issued = Date.UTC(2026, 9, 1); // before singleEvent's CREATED, so it counts as added
      const { call, requests } = await connect({
        mailboxes: { INBOX: { messages: [message(4), message(5), message(6)], uidValidity: 77n } },
        routes: calendarRoutes({ home: 'h2', 'ABC-DEF': 'w1' }, () =>
          xmlResponse(
            multistatus(`
<response><href>/123456/calendars/home/new.ics</href><propstat><prop><getetag>"1"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/123456/calendars/home/old.ics</href><status>HTTP/1.1 404 Not Found</status></response>
<sync-token>h2</sync-token>`),
          ),
        ),
      });
      const cursor = encodeCursor({
        t: issued,
        mail: { INBOX: { v: '77', n: 5 } },
        cal: { home: 'h1', 'ABC-DEF': 'w1', gone: 'x1' },
      });

      const result = await call('account_list_changes', { cursor });

      expect(result.isError).toBeFalsy();
      expect(result.structuredContent).toMatchObject({
        baseline: false,
        since: new Date(issued).toISOString(),
        mail: {
          newCount: 2,
          folders: [
            {
              folder: 'INBOX',
              state: 'ok',
              newCount: 2,
              truncated: false,
              messages: [
                { uid: 6, subject: 'Message 6', mailingList: false },
                { uid: 5, subject: 'Message 5', mailingList: false },
              ],
            },
          ],
        },
        calendar: {
          changedCount: 1,
          removedCount: 1,
          removedCalendars: ['gone'],
          calendars: [
            {
              calendarId: 'home',
              state: 'ok',
              changed: [{ id: 'home/new.ics', change: 'added', title: 'Design review' }],
              removed: ['home/old.ics'],
            },
            { calendarId: 'ABC-DEF', state: 'ok', changedCount: 0 },
          ],
        },
      });
      // Only the calendar whose token moved was asked for changes.
      const reports = requests.filter((r) => r.method === 'REPORT').map((r) => r.url);
      expect(reports).toEqual([`${HOME}home/`, `${HOME}home/`]);

      const next = decodeCursor(result.structuredContent?.cursor as string);
      expect(next.mail).toEqual({ INBOX: { v: '77', n: 7 } });
      expect(next.cal).toEqual({ home: 'h2', 'ABC-DEF': 'w1' });
      expect(next.t).toBeGreaterThan(issued);
    });

    it('marks an event created before the cursor as updated', async () => {
      const { call } = await connect({
        routes: calendarRoutes({ home: 'h2' }, () =>
          xmlResponse(
            multistatus(
              '<response><href>/123456/calendars/home/new.ics</href><propstat><prop><getetag>"2"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response><sync-token>h2</sync-token>',
            ),
          ),
        ),
      });
      const result = await call('account_list_changes', {
        mail: false,
        cursor: encodeCursor({ t: Date.UTC(2026, 11, 1), cal: { home: 'h1' } }),
      });
      expect(result.structuredContent).toMatchObject({
        calendar: {
          calendars: [
            { calendarId: 'home', changed: [{ change: 'updated' }] },
            { calendarId: 'ABC-DEF', state: 'untracked' },
          ],
        },
      });
    });

    it('resets a folder whose UIDVALIDITY changed and a calendar whose token expired', async () => {
      const { call } = await connect({
        mailboxes: { INBOX: { messages: [message(1)], uidValidity: 2n } },
        routes: calendarRoutes(
          { home: 'h9' },
          () => new Response('valid-sync-token', { status: 403 }),
        ),
      });
      const result = await call('account_list_changes', {
        cursor: encodeCursor({ t: 1, mail: { INBOX: { v: '1', n: 50 } }, cal: { home: 'h1' } }),
      });
      expect(result.structuredContent).toMatchObject({
        mail: { folders: [{ folder: 'INBOX', state: 'reset', newCount: 0 }] },
        calendar: {
          calendars: [
            { calendarId: 'home', state: 'reset' },
            { calendarId: 'ABC-DEF', state: 'untracked' },
          ],
        },
      });
      const next = decodeCursor(result.structuredContent?.cursor as string);
      expect(next.mail).toEqual({ INBOX: { v: '2', n: 2 } });
      expect(next.cal?.home).toBe('h9');
    });

    it('gives no new cursor when iCloud refuses the search, so the mail is not skipped', async () => {
      const { session } = createFakeSession({ INBOX: { messages: [message(5)] } });
      session.search.mockResolvedValueOnce(false as unknown as number[]);
      const { client, lines, reportAuthFailure } = await connect({
        imap: () => Promise.resolve(session),
      });
      const cursor = encodeCursor({ t: 1, mail: { INBOX: { v: '1', n: 5 } } });
      const args = { cursor, calendar: false };

      const refused = await client.callTool({ name: 'account_list_changes', arguments: args });
      expect(refused.isError).toBe(true);
      expect(JSON.stringify(refused.content)).toMatch(/refused the mail search/);
      expect(JSON.stringify(refused.content)).not.toContain('cursor');
      expect(lines.join('\n')).toContain('SEARCH_REFUSED');
      expect(lines.join('\n')).not.toContain(PASSWORD);
      expect(reportAuthFailure).not.toHaveBeenCalled();

      const again = await client.callTool({ name: 'account_list_changes', arguments: args });
      expect(JSON.stringify(again.content)).toContain('Message 5');
    });

    it('reports a failed STATUS as an iCloud problem and logs it', async () => {
      const { session } = createFakeSession({ INBOX: { messages: [] } });
      session.status.mockResolvedValueOnce(false as never);
      const { client, lines } = await connect({ imap: () => Promise.resolve(session) });
      const result = await client.callTool({
        name: 'account_list_changes',
        arguments: { calendar: false },
      });
      expect(result.isError).toBe(true);
      expect(JSON.stringify(result.content)).toMatch(/Could not reach iCloud Mail/);
      expect(lines.join('\n')).toContain('STATUS_FAILED');
    });

    it('keeps the state of a section that was switched off', async () => {
      const { call, imap } = await connect({ routes: calendarRoutes({ home: 'h1' }) });
      const result = await call('account_list_changes', {
        mail: false,
        cursor: encodeCursor({ t: 1, mail: { INBOX: { v: '1', n: 9 } }, cal: { home: 'h1' } }),
      });
      expect(result.structuredContent).not.toHaveProperty('mail');
      expect(imap).not.toHaveBeenCalled();
      expect(decodeCursor(result.structuredContent?.cursor as string).mail).toEqual({
        INBOX: { v: '1', n: 9 },
      });
    });

    it('rejects a bad cursor before connecting', async () => {
      const { call, imap, requests } = await connect({});
      const result = await call('account_list_changes', { cursor: 'c1.not-a-cursor' });
      expect(result.isError).toBe(true);
      expect(textOf(result)).toMatch(/without a cursor to start again/);
      expect(imap).not.toHaveBeenCalled();
      expect(requests).toHaveLength(0);
    });

    it('validates folders', async () => {
      const { call, imap } = await connect({});
      const tooMany = await call('account_list_changes', {
        folders: ['a', 'b', 'c', 'd', 'e', 'f'],
      });
      expect(tooMany.isError).toBe(true);
      const none = await call('account_list_changes', { folders: [] });
      expect(none.isError).toBe(true);
      expect(imap).not.toHaveBeenCalled();
    });

    it('points at mail_list_folders for an unknown folder', async () => {
      const { call } = await connect({ mailboxes: {} });
      const result = await call('account_list_changes', { folders: ['Nope'], calendar: false });
      expect(result.isError).toBe(true);
      expect(textOf(result)).toMatch(/mail_list_folders/);
    });

    it('reports rejected credentials once without leaking them', async () => {
      const { call, lines, reportAuthFailure } = await connect({
        imap: authFailed,
        routes: [() => new Response('no', { status: 401 })],
      });
      const result = await call('account_list_changes');
      expect(result.isError).toBe(true);
      expect(textOf(result)).toMatch(/rejected the Apple ID or app-specific password/);
      expect(reportAuthFailure).toHaveBeenCalledTimes(1);
      const output = lines.join('\n') + textOf(result);
      expect(output).not.toContain(PASSWORD);
      expect(output).not.toContain(APPLE_ID);
    });
  });

  it('does not blame iCloud Mail for a failure outside mail', async () => {
    const { call, lines } = await connect({
      routes: [
        () => {
          throw new TypeError('calendar parse went wrong');
        },
      ],
    });
    const result = await call('account_list_changes');
    expect(result.isError).toBe(true);
    expect(textOf(result)).not.toMatch(/iCloud Mail/);
    expect(lines.join('\n')).not.toContain('IMAP tool failed');
  });

  describe('account_get_identity', () => {
    it('returns the display name and emails iCloud reports', async () => {
      const { call } = await connect({
        routes: [
          (req) =>
            req.url === 'https://caldav.icloud.com/123456/principal/' &&
            req.body.includes('calendar-user-address-set')
              ? xmlResponse(
                  multistatus(
                    '<response><href>/123456/principal/</href><propstat><prop><displayname>Sam Example</displayname><cal:calendar-user-address-set><href>mailto:sam@example.com</href><href preferred="1">mailto:sam@icloud.com</href></cal:calendar-user-address-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>',
                  ),
                )
              : undefined,
        ],
      });
      const result = await call('account_get_identity');
      expect(result.structuredContent).toEqual({
        displayName: 'Sam Example',
        email: 'sam@icloud.com',
        emails: ['sam@icloud.com', 'sam@example.com'],
      });
    });

    it('reports rejected credentials without leaking them', async () => {
      const { call, lines, reportAuthFailure } = await connect({
        routes: [() => new Response('no', { status: 401 })],
      });
      const result = await call('account_get_identity');
      expect(result.isError).toBe(true);
      expect(reportAuthFailure).toHaveBeenCalledTimes(1);
      expect(lines.join('\n') + textOf(result)).not.toContain(PASSWORD);
    });
  });

  describe('account_diagnose_mail', () => {
    it('walks login, LIST and STATUS and reports capabilities', async () => {
      const { call, session } = await connect({ mailboxes: { INBOX: { messages: [message(1)] } } });
      const result = await call('account_diagnose_mail');
      expect(result.isError).toBeFalsy();
      expect(result.structuredContent).toMatchObject({
        ok: true,
        host: 'imap.mail.me.com',
        port: 993,
        tls: true,
        authenticated: true,
        capabilities: ['IDLE', 'IMAP4rev1', 'UIDPLUS'],
        server: { name: 'Fake IMAP', vendor: 'Example', version: '1.0' },
        steps: [
          { step: 'connect and log in', ok: true },
          { step: 'list folders', ok: true },
          { step: 'status INBOX', ok: true, detail: '1 messages' },
        ],
      });
      expect(session.getMailboxLock).not.toHaveBeenCalled();
      expect(session.logout).toHaveBeenCalledTimes(1);
    });

    it('says the credentials were rejected, reports it, and leaks nothing', async () => {
      const { call, lines, reportAuthFailure } = await connect({ imap: authFailed });
      const result = await call('account_diagnose_mail');
      expect(result.isError).toBeFalsy();
      expect(result.structuredContent).toMatchObject({
        ok: false,
        authenticated: false,
        steps: [
          { step: 'connect and log in', ok: false, error: expect.stringMatching(/rejected/) },
        ],
      });
      expect(reportAuthFailure).toHaveBeenCalledTimes(1);
      const output = lines.join('\n') + textOf(result);
      expect(output).not.toContain(PASSWORD);
      expect(output).not.toContain(APPLE_ID);
    });

    it('gives the network error code but not its message', async () => {
      const { call, reportAuthFailure } = await connect({
        imap: () =>
          Promise.reject(
            Object.assign(new Error(`getaddrinfo ENOTFOUND for ${APPLE_ID}`), {
              code: 'ENOTFOUND',
            }),
          ),
      });
      const result = await call('account_diagnose_mail');
      expect(result.structuredContent).toMatchObject({
        ok: false,
        steps: [{ ok: false, error: 'IMAP request failed (ENOTFOUND)' }],
      });
      expect(textOf(result)).not.toContain(APPLE_ID);
      expect(reportAuthFailure).not.toHaveBeenCalled();
    });
  });

  describe('account_diagnose_dav', () => {
    it('checks CalDAV and CardDAV discovery and reports shard hosts only', async () => {
      const { call } = await connect({});
      const result = await call('account_diagnose_dav');
      expect(result.isError).toBeFalsy();
      expect(result.structuredContent).toMatchObject({
        ok: true,
        services: [
          {
            service: 'caldav',
            ok: true,
            host: 'caldav.icloud.com',
            homeHost: 'p42-caldav.icloud.com',
            steps: [
              { step: 'find principal', ok: true },
              { step: 'find calendar home', ok: true },
              { step: 'list calendars', ok: true, detail: '2 calendars' },
            ],
          },
          {
            service: 'carddav',
            ok: true,
            host: 'contacts.icloud.com',
            homeHost: 'p42-contacts.icloud.com',
            steps: [
              { step: 'find principal and address book home', ok: true },
              { step: 'list address books', ok: true, detail: '1 address books' },
              { step: 'count contacts', ok: true, detail: '3 vCards' },
            ],
          },
        ],
      });
      // Paths carry the account's numeric id; only hosts go out.
      expect(textOf(result)).not.toContain('123456');
    });

    it('reports rejected credentials once without leaking them', async () => {
      const { call, lines, requests, reportAuthFailure } = await connect({
        routes: [() => new Response('no', { status: 401 })],
      });
      const result = await call('account_diagnose_dav');
      expect(result.structuredContent).toMatchObject({
        ok: false,
        services: [
          { service: 'caldav', ok: false, steps: [{ step: 'find principal', ok: false }] },
          { service: 'carddav', ok: false },
        ],
      });
      expect(reportAuthFailure).toHaveBeenCalledTimes(1);
      expect(requests.every((r) => ['PROPFIND', 'REPORT'].includes(r.method))).toBe(true);
      const output = lines.join('\n') + textOf(result);
      expect(output).not.toContain(PASSWORD);
      expect(output).not.toContain(APPLE_ID);
    });
  });
});
