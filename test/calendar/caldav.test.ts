import { inspect } from 'node:util';
import { describe, expect, it } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { CalDavClient, CalDavError, parseMultistatus } from '../../src/tools/calendar/caldav.js';
import {
  FEED_URL,
  HOME,
  ROOT,
  calendarsWithSubscriptionResponse,
  eventsResponse,
  fakeICloud,
  multistatus,
  xmlResponse,
} from './fakeICloud.js';
import { singleEvent } from './fixtures.js';

const credentials = new AppleCredentials('me@icloud.com', 'abcd-efgh-ijkl-mnop');
const expectedAuth = `Basic ${Buffer.from('me@icloud.com:abcd-efgh-ijkl-mnop').toString('base64')}`;

describe('CalDavClient', () => {
  it('discovers the calendar home through the principal', async () => {
    const { fetch, requests } = fakeICloud();
    const client = new CalDavClient(credentials, { fetch });
    expect(await client.calendarHome()).toBe(HOME);
    expect(requests.map((r) => [r.method, r.url, r.headers.depth])).toEqual([
      ['PROPFIND', ROOT, '0'],
      ['PROPFIND', 'https://caldav.icloud.com/123456/principal/', '0'],
    ]);
    expect(requests.every((r) => r.headers.authorization === expectedAuth)).toBe(true);

    // Cached for the life of the client.
    await client.calendarHome();
    expect(requests).toHaveLength(2);
  });

  it('lists calendar collections with clean metadata', async () => {
    const { fetch } = fakeICloud();
    const calendars = await new CalDavClient(credentials, { fetch }).listCalendars();
    expect(calendars).toEqual([
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/home/',
        displayName: 'Home',
        description: 'Family stuff',
        color: '#34AADC',
        timeZone: 'Europe/London',
        components: ['VEVENT'],
        readOnly: false,
        subscription: null,
        syncToken: 'home-token-1',
      },
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/ABC-DEF/',
        displayName: 'Shared & Work',
        description: null,
        color: null,
        timeZone: null,
        components: ['VEVENT'],
        readOnly: true,
        subscription: null,
        syncToken: 'work-token-1',
      },
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/tasks/',
        displayName: 'Reminders',
        description: null,
        color: null,
        timeZone: null,
        components: ['VTODO'],
        readOnly: false,
        subscription: null,
        syncToken: null,
      },
    ]);
  });

  it('queries events with a UTC time-range filter, widened for all-day events in other zones', async () => {
    const calendar = 'https://p42-caldav.icloud.com/123456/calendars/home/';
    const { fetch, requests } = fakeICloud([
      (req) =>
        req.method === 'REPORT' && req.url === calendar
          ? xmlResponse(eventsResponse({ '/123456/calendars/home/single.ics': singleEvent }))
          : undefined,
    ]);
    const objects = await new CalDavClient(credentials, { fetch }).queryEvents(
      calendar,
      Date.parse('2026-12-01T00:00:00Z'),
      Date.parse('2026-12-08T00:00:00Z'),
    );
    expect(objects).toEqual([
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/home/single.ics',
        etag: '"etag-1"',
        // XML parsing normalises CRLF to LF; ical.js reads either.
        data: singleEvent.replace(/\r\n/g, '\n'),
      },
    ]);
    const report = requests.at(-1)!;
    expect(report.headers.depth).toBe('1');
    expect(report.body).toContain(
      '<c:time-range start="20261129T220000Z" end="20261209T020000Z"/>',
    );
    expect(report.body).toContain('<c:comp-filter name="VEVENT">');
  });

  it('fetches one object with calendar-multiget, or null when missing', async () => {
    const object = 'https://p42-caldav.icloud.com/123456/calendars/home/single.ics';
    const { fetch, requests } = fakeICloud([
      (req) => {
        if (req.method !== 'REPORT') return undefined;
        return req.body.includes('single.ics')
          ? xmlResponse(eventsResponse({ '/123456/calendars/home/single.ics': singleEvent }))
          : xmlResponse(
              '<multistatus xmlns="DAV:"><response><href>/x</href><status>HTTP/1.1 404 Not Found</status></response></multistatus>',
            );
      },
    ]);
    const client = new CalDavClient(credentials, { fetch });
    expect((await client.getObject(object))?.data).toContain('UID:single-1');
    expect(requests.at(-1)?.url).toBe('https://p42-caldav.icloud.com/123456/calendars/home/');
    expect(requests.at(-1)?.body).toContain('<d:href>/123456/calendars/home/single.ics</d:href>');
    expect(await client.getObject(object.replace('single', 'missing'))).toBeNull();
  });

  it('follows redirects within iCloud and keeps authenticating', async () => {
    let redirected = false;
    const { fetch, requests } = fakeICloud([
      (req) => {
        if (req.url === ROOT && !redirected) {
          redirected = true;
          return new Response(null, {
            status: 301,
            headers: { Location: 'https://p01-caldav.icloud.com/' },
          });
        }
        if (req.url === 'https://p01-caldav.icloud.com/') {
          return xmlResponse(
            '<multistatus xmlns="DAV:"><response><href>/</href><propstat><prop><current-user-principal><href>/123456/principal/</href></current-user-principal></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>',
          );
        }
        if (req.url === 'https://p01-caldav.icloud.com/123456/principal/') {
          return xmlResponse(
            `<multistatus xmlns="DAV:"><response><href>/123456/principal/</href><propstat><prop><calendar-home-set xmlns="urn:ietf:params:xml:ns:caldav"><href xmlns="DAV:">/123456/calendars</href></calendar-home-set></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>`,
          );
        }
        return undefined;
      },
    ]);
    const home = await new CalDavClient(credentials, { fetch }).calendarHome();
    expect(home).toBe('https://p01-caldav.icloud.com/123456/calendars/');
    expect(requests.map((r) => r.url)).toEqual([
      ROOT,
      'https://p01-caldav.icloud.com/',
      'https://p01-caldav.icloud.com/123456/principal/',
    ]);
    expect(requests.every((r) => r.headers.authorization === expectedAuth)).toBe(true);
    expect(fetch.mock.calls.every(([, init]) => init?.redirect === 'manual')).toBe(true);
  });

  it.each([
    'https://evil.example.com/',
    'http://caldav.icloud.com/',
    'https://icloud.com.evil.example/',
  ])('never sends credentials to %s, even via redirect', async (location) => {
    const { fetch, requests } = fakeICloud([
      (req) =>
        req.url === ROOT
          ? new Response(null, { status: 302, headers: { Location: location } })
          : undefined,
    ]);
    await expect(new CalDavClient(credentials, { fetch }).calendarHome()).rejects.toThrow(
      /Refusing to send credentials/,
    );
    expect(requests.map((r) => r.url)).toEqual([ROOT]);
  });

  it('refuses a non-iCloud base URL outright', async () => {
    const { fetch } = fakeICloud();
    const client = new CalDavClient(credentials, { fetch, baseUrl: 'https://example.com/' });
    await expect(client.calendarHome()).rejects.toThrow(CalDavError);
    expect(fetch).not.toHaveBeenCalled();
  });

  it('reports a 401 as an auth failure', async () => {
    const { fetch } = fakeICloud([() => new Response('nope', { status: 401 })]);
    const error = await new CalDavClient(credentials, { fetch })
      .calendarHome()
      .catch((e: unknown) => e);
    expect(error).toBeInstanceOf(CalDavError);
    expect(error).toMatchObject({ isAuthFailure: true });
    expect(String(error)).not.toContain('abcd');
  });

  it('wraps network failures and other statuses', async () => {
    const failing = new CalDavClient(credentials, {
      fetch: () => Promise.reject(new TypeError('fetch failed')),
    });
    await expect(failing.calendarHome()).rejects.toThrow('Request to iCloud Calendar failed');

    const { fetch } = fakeICloud([() => new Response('busy', { status: 503 })]);
    const error = await new CalDavClient(credentials, { fetch })
      .calendarHome()
      .catch((e: unknown) => e);
    expect(error).toMatchObject({ status: 503, isAuthFailure: false });
  });
});

describe('CalDavClient sync and identity', () => {
  const calendar = 'https://p42-caldav.icloud.com/123456/calendars/home/';

  it('reports changed and removed members and the new token (RFC 6578)', async () => {
    const { fetch, requests } = fakeICloud([
      (req) =>
        req.method === 'REPORT' && req.url === calendar
          ? xmlResponse(
              multistatus(`
<response><href>/123456/calendars/home/</href><propstat><prop><getetag>"c"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/123456/calendars/home/new.ics</href><propstat><prop><getetag>"1"</getetag></prop><status>HTTP/1.1 200 OK</status></propstat></response>
<response><href>/123456/calendars/home/gone.ics</href><status>HTTP/1.1 404 Not Found</status></response>
<sync-token>home-token-2</sync-token>`),
            )
          : undefined,
    ]);
    const result = await new CalDavClient(credentials, { fetch }).syncCollection(
      calendar,
      'home-token-1',
    );
    expect(result).toEqual({
      expired: false,
      token: 'home-token-2',
      changed: [`${calendar}new.ics`],
      removed: [`${calendar}gone.ics`],
    });
    const [report] = requests;
    expect(report?.body).toContain('<d:sync-token>home-token-1</d:sync-token>');
    expect(report?.body).toContain('<d:sync-level>1</d:sync-level>');
  });

  it('escapes the token it sends back', async () => {
    const { fetch, requests } = fakeICloud([
      () => xmlResponse(multistatus('<sync-token>t2</sync-token>')),
    ]);
    await new CalDavClient(credentials, { fetch }).syncCollection(calendar, '<x>&"');
    expect(requests[0]?.body).not.toContain('<x>');
  });

  it.each([403, 409])('treats a %i from sync-collection as an expired token', async (status) => {
    const { fetch } = fakeICloud([() => new Response('valid-sync-token', { status })]);
    const result = await new CalDavClient(credentials, { fetch }).syncCollection(calendar, 'old');
    expect(result).toEqual({ expired: true });
  });

  it('still throws auth failures from sync-collection', async () => {
    const { fetch } = fakeICloud([() => new Response('no', { status: 401 })]);
    await expect(
      new CalDavClient(credentials, { fetch }).syncCollection(calendar, 'old'),
    ).rejects.toMatchObject({ isAuthFailure: true });
  });

  it('fetches several objects in one multiget', async () => {
    const { fetch, requests } = fakeICloud([
      (req) =>
        req.method === 'REPORT'
          ? xmlResponse(eventsResponse({ '/123456/calendars/home/a.ics': singleEvent }))
          : undefined,
    ]);
    const objects = await new CalDavClient(credentials, { fetch }).multiget(calendar, [
      `${calendar}a.ics`,
      `${calendar}b.ics`,
    ]);
    expect(objects.map((o) => o.url)).toEqual([`${calendar}a.ics`]);
    expect(requests[0]?.body).toContain('<d:href>/123456/calendars/home/b.ics</d:href>');
    expect(await new CalDavClient(credentials, { fetch }).multiget(calendar, [])).toEqual([]);
    expect(requests).toHaveLength(1);
  });

  it('reads the principal display name and emails, preferred first', async () => {
    const { fetch } = fakeICloud([
      (req) =>
        req.url === 'https://caldav.icloud.com/123456/principal/' &&
        req.body.includes('calendar-user-address-set')
          ? xmlResponse(
              multistatus(
                `<response><href>/123456/principal/</href><propstat><prop><displayname>Sam Example</displayname><cal:calendar-user-address-set><href>urn:uuid:abc</href><href>mailto:sam@example.com</href><href preferred="1">mailto:sam@icloud.com</href><href>mailto:sam@icloud.com</href></cal:calendar-user-address-set></prop><status>HTTP/1.1 200 OK</status></propstat></response>`,
              ),
            )
          : undefined,
    ]);
    expect(await new CalDavClient(credentials, { fetch }).principalInfo()).toEqual({
      displayName: 'Sam Example',
      emails: ['sam@icloud.com', 'sam@example.com'],
    });
  });
});

describe('parseMultistatus', () => {
  it('rejects bodies that are not multistatus', () => {
    expect(() => parseMultistatus('<html>oops</html>')).toThrow(CalDavError);
  });
});

describe('CalDavClient subscribed calendars', () => {
  it('lists a subscribed calendar with its feed hidden behind FeedUrl', async () => {
    const { fetch, requests } = fakeICloud([
      (req) =>
        req.method === 'PROPFIND' && req.url === HOME
          ? xmlResponse(calendarsWithSubscriptionResponse())
          : undefined,
    ]);
    const calendars = await new CalDavClient(credentials, { fetch }).listCalendars();
    const subscribed = calendars.find((c) => c.subscription !== null);
    expect(subscribed).toMatchObject({
      url: 'https://p42-caldav.icloud.com/123456/calendars/sub-1234/',
      displayName: 'Google Work',
      color: '#FF2968',
      components: [],
      readOnly: true,
      syncToken: null,
    });
    expect(subscribed?.subscription?.feed?.href).toBe(FEED_URL);
    // The feed address carries a secret: it never comes out as text.
    const asText = `${JSON.stringify(calendars)} ${inspect(calendars, { depth: 10 })} ${String(subscribed?.subscription?.feed)}`;
    expect(asText).not.toContain('s3cr3t');
    // The listing asks for CalendarServer's source property.
    expect(requests.at(-1)?.body).toContain('<cs:source/>');
  });

  it('keeps a subscription whose feed address is missing', async () => {
    const { fetch } = fakeICloud([
      (req) =>
        req.method === 'PROPFIND' && req.url === HOME
          ? xmlResponse(calendarsWithSubscriptionResponse(null))
          : undefined,
    ]);
    const calendars = await new CalDavClient(credentials, { fetch }).listCalendars();
    expect(calendars.find((c) => c.subscription !== null)?.subscription).toEqual({ feed: null });
  });
});
