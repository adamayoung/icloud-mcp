import { vi } from 'vitest';
import type { FetchFn } from '../../src/tools/contacts/carddav.js';

export const ROOT = 'https://contacts.icloud.com/';
export const PRINCIPAL = 'https://contacts.icloud.com/123456/principal/';
export const HOME = 'https://p42-contacts.icloud.com/123456/carddav/';
export const BOOK = `${HOME}card/`;
/** iCloud writes the home with an explicit port; URL parsing drops it. */
const HOME_HREF = 'https://p42-contacts.icloud.com:443/123456/carddav/';

export const multistatus = (inner: string) =>
  `<?xml version="1.0" encoding="UTF-8"?>
<multistatus xmlns="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">${inner}</multistatus>`;

const ok = (prop: string) =>
  `<propstat><prop>${prop}</prop><status>HTTP/1.1 200 OK</status></propstat>`;

export const principalResponse = multistatus(
  `<response><href>/</href>${ok('<current-user-principal><href>/123456/principal/</href></current-user-principal>')}</response>`,
);

export const homeResponse = multistatus(
  `<response><href>/123456/principal/</href>${ok(`<card:addressbook-home-set><href xmlns="DAV:">${HOME_HREF}</href></card:addressbook-home-set>`)}</response>`,
);

export const addressBooksResponse = multistatus(`
<response>
  <href>/123456/carddav/</href>
  ${ok('<resourcetype><collection/></resourcetype>')}
</response>
<response>
  <href>/123456/carddav/card/</href>
  ${ok('<resourcetype><collection/><card:addressbook/></resourcetype><displayname>card</displayname>')}
</response>`);

/** Escaped the way iCloud does it: markup characters, plus every CR as `&#13;`. */
const escape = (s: string) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/\r/g, '&#13;');

export const cardsResponse = (cards: Record<string, string>, etags: Record<string, string> = {}) =>
  multistatus(
    Object.entries(cards)
      .map(
        ([href, vcf]) =>
          `<response><href>${href}</href>${ok(`<getetag>${escape(etags[href] ?? '"etag-1"')}</getetag><card:address-data>${escape(vcf)}</card:address-data>`)}</response>`,
      )
      .join(''),
  );

/** Depth 1 PROPFIND of the address book: itself plus one member per card. */
export const membersResponse = (names: string[]) =>
  multistatus(
    `<response><href>/123456/carddav/card/</href>${ok('<resourcetype><collection/><card:addressbook/></resourcetype><getetag>"ctag"</getetag>')}</response>` +
      names
        .map(
          (name) =>
            `<response><href>/123456/carddav/card/${name}</href>${ok('<resourcetype/><getetag>"etag-1"</getetag>')}</response>`,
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

export const xmlResponse = (body: string, status = 207) =>
  new Response(body, { status, headers: { 'Content-Type': 'application/xml' } });

/**
 * A fetch that answers iCloud's CardDAV discovery and serves `cards` (resource name -> vCard)
 * from the `card` address book to addressbook-query and addressbook-multiget REPORTs. A PUT
 * honours If-Match / If-None-Match like iCloud, stores the card in `cards` and bumps its ETag.
 */
export function fakeICloud(initial: Record<string, string> = {}, routes: Route[] = []) {
  const requests: FakeRequest[] = [];
  const cards: Record<string, string> = { ...initial };
  /** Resource name -> current ETag (quoted). */
  const etags: Record<string, string> = Object.fromEntries(
    Object.keys(cards).map((name) => [name, '"etag-1"']),
  );
  let version = 1;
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
    if (req.method === 'PROPFIND' && req.url === PRINCIPAL) {
      return Promise.resolve(xmlResponse(homeResponse));
    }
    if (req.method === 'PROPFIND' && req.url === HOME) {
      return Promise.resolve(xmlResponse(addressBooksResponse));
    }
    if (req.method === 'PROPFIND' && req.url === BOOK) {
      return Promise.resolve(xmlResponse(membersResponse(Object.keys(cards))));
    }
    if (req.method === 'PUT' && req.url.startsWith(BOOK)) {
      const name = decodeURIComponent(req.url.slice(BOOK.length));
      const exists = name in cards;
      const ifMatch = req.headers['if-match'];
      const ifNoneMatch = req.headers['if-none-match'];
      if (
        (ifMatch !== undefined && (!exists || etags[name] !== ifMatch)) ||
        (ifNoneMatch === '*' && exists)
      ) {
        return Promise.resolve(new Response('', { status: 412 }));
      }
      cards[name] = req.body;
      etags[name] = `"etag-${++version}"`;
      return Promise.resolve(
        new Response(null, { status: exists ? 204 : 201, headers: { ETag: etags[name] } }),
      );
    }
    if (req.method === 'REPORT' && req.url === BOOK) {
      // Like iCloud, only multiget returns cards here; an unfiltered addressbook-query gets none.
      if (!req.body.includes('addressbook-multiget')) {
        return Promise.resolve(xmlResponse(multistatus('')));
      }
      const entries = Object.entries(cards).map(
        ([name, vcf]) => [`/123456/carddav/card/${name}`, vcf] as const,
      );
      const wanted = entries.filter(([href]) => req.body.includes(`<d:href>${href}</d:href>`));
      const hrefEtags = Object.fromEntries(
        Object.entries(etags).map(([name, etag]) => [`/123456/carddav/card/${name}`, etag]),
      );
      return Promise.resolve(xmlResponse(cardsResponse(Object.fromEntries(wanted), hrefEtags)));
    }
    return Promise.resolve(new Response('not found', { status: 404 }));
  });
  return { fetch, requests, cards, etags };
}
