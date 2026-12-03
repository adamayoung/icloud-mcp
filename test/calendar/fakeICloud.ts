import { vi } from 'vitest';
import type { FetchFn } from '../../src/tools/calendar/caldav.js';

export const ROOT = 'https://caldav.icloud.com/';
export const HOME = 'https://p42-caldav.icloud.com/123456/calendars/';
/** iCloud writes the home with an explicit port; URL parsing drops it. */
const HOME_HREF = 'https://p42-caldav.icloud.com:443/123456/calendars/';

export const multistatus = (inner: string) =>
  `<?xml version="1.0" encoding="UTF-8"?>
<multistatus xmlns="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav">${inner}</multistatus>`;

const ok = (prop: string) =>
  `<propstat><prop>${prop}</prop><status>HTTP/1.1 200 OK</status></propstat>`;

export const principalResponse = multistatus(
  `<response><href>/</href>${ok('<current-user-principal><href>/123456/principal/</href></current-user-principal>')}</response>`,
);

export const homeResponse = multistatus(
  `<response><href>/123456/principal/</href>${ok(`<cal:calendar-home-set><href xmlns="DAV:">${HOME_HREF}</href></cal:calendar-home-set>`)}</response>`,
);

const VTIMEZONE_LONDON = `BEGIN:VCALENDAR
VERSION:2.0
BEGIN:VTIMEZONE
TZID:Europe/London
END:VTIMEZONE
END:VCALENDAR`;

/** Sync tokens the default calendar listing reports. */
export const DEFAULT_SYNC_TOKENS = { home: 'home-token-1', 'ABC-DEF': 'work-token-1' };

const syncToken = (token: string | undefined) =>
  token === undefined ? '' : `<sync-token>${token}</sync-token>`;

/** The calendar home listing, with the given sync tokens on the two event calendars. */
export const calendarsResponseWith = (
  tokens: { home?: string; 'ABC-DEF'?: string } = DEFAULT_SYNC_TOKENS,
) =>
  multistatus(`
<response>
  <href>/123456/calendars/</href>
  ${ok('<resourcetype><collection/></resourcetype>')}
</response>
<response>
  <href>/123456/calendars/home/</href>
  <propstat><prop>
    <resourcetype><collection/><cal:calendar/></resourcetype>
    <displayname>Home</displayname>
    <cal:calendar-description>Family stuff</cal:calendar-description>
    <calendar-color xmlns="http://apple.com/ns/ical/" symbolic-color="custom">#34AADCFF</calendar-color>
    <cal:calendar-timezone>${VTIMEZONE_LONDON}</cal:calendar-timezone>
    <cal:supported-calendar-component-set><cal:comp name="VEVENT"/></cal:supported-calendar-component-set>
    <current-user-privilege-set><privilege><read/></privilege><privilege><write/></privilege></current-user-privilege-set>
    ${syncToken(tokens.home)}
  </prop><status>HTTP/1.1 200 OK</status></propstat>
  <propstat><prop><getctag/></prop><status>HTTP/1.1 404 Not Found</status></propstat>
</response>
<response>
  <href>/123456/calendars/ABC-DEF/</href>
  ${ok(`<resourcetype><collection/><cal:calendar/></resourcetype>
    <displayname>Shared &amp; Work</displayname>
    <cal:supported-calendar-component-set><cal:comp name="VEVENT"/></cal:supported-calendar-component-set>
    <current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>
    ${syncToken(tokens['ABC-DEF'])}`)}
</response>
<response>
  <href>/123456/calendars/tasks/</href>
  ${ok(`<resourcetype><collection/><cal:calendar/></resourcetype>
    <displayname>Reminders</displayname>
    <cal:supported-calendar-component-set><cal:comp name="VTODO"/></cal:supported-calendar-component-set>`)}
</response>
<response>
  <href>/123456/calendars/inbox/</href>
  ${ok('<resourcetype><collection/><cal:schedule-inbox/></resourcetype>')}
</response>`);

export const calendarsResponse = calendarsResponseWith();

const escape = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');

export const eventsResponse = (objects: Record<string, string>) =>
  multistatus(
    Object.entries(objects)
      .map(
        ([href, ics]) =>
          `<response><href>${href}</href>${ok(`<getetag>"etag-1"</getetag><cal:calendar-data>${escape(ics)}</cal:calendar-data>`)}</response>`,
      )
      .join(''),
  );

export interface FakeRequest {
  method: string;
  url: string;
  headers: Record<string, string>;
  body: string;
}

export type Route = (req: FakeRequest) => Response | undefined;

/** A fetch that answers iCloud's discovery and the given routes, and records every request. */
export function fakeICloud(routes: Route[] = []) {
  const requests: FakeRequest[] = [];
  const fetch = vi.fn<FetchFn>((input, init) => {
    const req: FakeRequest = {
      method: init?.method ?? 'GET',
      url: input instanceof Request ? input.url : input.toString(),
      headers: Object.fromEntries(new Headers(init?.headers).entries()),
      body: typeof init?.body === 'string' ? init.body : '',
    };
    requests.push(req);
    for (const route of routes) {
      const response = route(req);
      if (response) return Promise.resolve(response);
    }
    if (req.method === 'PROPFIND' && req.url === ROOT) {
      return Promise.resolve(xmlResponse(principalResponse));
    }
    if (req.method === 'PROPFIND' && req.url === 'https://caldav.icloud.com/123456/principal/') {
      return Promise.resolve(xmlResponse(homeResponse));
    }
    if (req.method === 'PROPFIND' && req.url === HOME) {
      return Promise.resolve(xmlResponse(calendarsResponse));
    }
    return Promise.resolve(new Response('not found', { status: 404 }));
  });
  return { fetch, requests };
}

export const xmlResponse = (body: string, status = 207) =>
  new Response(body, { status, headers: { 'Content-Type': 'application/xml' } });

/** The secret feed address of the subscribed calendar below. */
export const FEED_URL =
  'webcal://calendar.example.com/ical/work%40example.com/private-s3cr3t/basic.ics';

/** The calendar home listing plus a subscribed (webcal) calendar, as CalendarServer shows it. */
export const calendarsWithSubscriptionResponse = (source: string | null = FEED_URL) =>
  calendarsResponse.replace(
    '</multistatus>',
    `<response>
  <href>/123456/calendars/sub-1234/</href>
  ${ok(`<resourcetype><collection/><subscribed xmlns="http://calendarserver.org/ns/"/></resourcetype>
    <displayname>Google Work</displayname>
    <calendar-color xmlns="http://apple.com/ns/ical/">#FF2968FF</calendar-color>
    <current-user-privilege-set><privilege><read/></privilege></current-user-privilege-set>
    ${source === null ? '' : `<source xmlns="http://calendarserver.org/ns/"><href>${source}</href></source>`}`)}
</response></multistatus>`,
  );
