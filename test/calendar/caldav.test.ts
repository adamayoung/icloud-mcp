import { describe, expect, it } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { CalDavClient, CalDavError, parseMultistatus } from '../../src/tools/calendar/caldav.js';
import { HOME, ROOT, eventsResponse, fakeICloud, xmlResponse } from './fakeICloud.js';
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
      },
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/ABC-DEF/',
        displayName: 'Shared & Work',
        description: null,
        color: null,
        timeZone: null,
        components: ['VEVENT'],
        readOnly: true,
      },
      {
        url: 'https://p42-caldav.icloud.com/123456/calendars/tasks/',
        displayName: 'Reminders',
        description: null,
        color: null,
        timeZone: null,
        components: ['VTODO'],
        readOnly: false,
      },
    ]);
  });

  it('queries events with a UTC time-range filter', async () => {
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
      '<c:time-range start="20261201T000000Z" end="20261208T000000Z"/>',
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

describe('parseMultistatus', () => {
  it('rejects bodies that are not multistatus', () => {
    expect(() => parseMultistatus('<html>oops</html>')).toThrow(CalDavError);
  });
});
