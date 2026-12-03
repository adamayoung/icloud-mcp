import { describe, expect, it } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { CardDavClient, CardDavError, assertICloudUrl } from '../../src/tools/contacts/carddav.js';
import { BOOK, HOME, PRINCIPAL, ROOT, fakeICloud, xmlResponse } from './fakeICloud.js';
import { jane } from './fixtures.js';

const credentials = new AppleCredentials('me@icloud.com', 'abcd-efgh-ijkl-mnop');
const expectedAuth = `Basic ${Buffer.from('me@icloud.com:abcd-efgh-ijkl-mnop').toString('base64')}`;

describe('CardDavClient', () => {
  it('discovers the address book home through the principal', async () => {
    const { fetch, requests } = fakeICloud();
    const client = new CardDavClient(credentials, { fetch });
    expect(await client.addressBookHome()).toBe(HOME);
    expect(requests.map((r) => [r.method, r.url, r.headers.depth])).toEqual([
      ['PROPFIND', ROOT, '0'],
      ['PROPFIND', PRINCIPAL, '0'],
    ]);
    expect(requests.every((r) => r.headers.authorization === expectedAuth)).toBe(true);
    await client.addressBookHome();
    expect(requests).toHaveLength(2);
  });

  it('lists address books only', async () => {
    const { fetch } = fakeICloud();
    expect(await new CardDavClient(credentials, { fetch }).listAddressBooks()).toEqual([
      { url: BOOK, displayName: 'card' },
    ]);
  });

  it('lists every card with an unfiltered addressbook-query', async () => {
    const { fetch, requests } = fakeICloud({ 'jane.vcf': jane });
    const cards = await new CardDavClient(credentials, { fetch }).listCards(BOOK);
    expect(cards).toEqual([
      { url: `${BOOK}jane.vcf`, etag: '"etag-1"', data: jane.replace(/\r\n/g, '\n').trim() },
    ]);
    const report = requests.at(-1)!;
    expect(report).toMatchObject({ method: 'REPORT', url: BOOK });
    expect(report.headers.depth).toBe('1');
    expect(report.body).toContain('addressbook-query');
    expect(report.body).not.toContain('filter');
  });

  it('gets one card with a multiget and returns null when it is missing', async () => {
    const { fetch, requests } = fakeICloud({ 'jane.vcf': jane });
    const client = new CardDavClient(credentials, { fetch });
    expect((await client.getCard(`${BOOK}jane.vcf`))?.url).toBe(`${BOOK}jane.vcf`);
    expect(requests.at(-1)!.body).toContain('<d:href>/123456/carddav/card/jane.vcf</d:href>');
    expect(await client.getCard(`${BOOK}nobody.vcf`)).toBeNull();
  });

  it('only ever sends PROPFIND and REPORT', async () => {
    const { fetch, requests } = fakeICloud({ 'jane.vcf': jane });
    const client = new CardDavClient(credentials, { fetch });
    await client.listCards((await client.listAddressBooks())[0]!.url);
    expect(new Set(requests.map((r) => r.method))).toEqual(new Set(['PROPFIND', 'REPORT']));
  });

  it('reports a 401 as an auth failure', async () => {
    const { fetch } = fakeICloud({}, [() => new Response('', { status: 401 })]);
    const error = await new CardDavClient(credentials, { fetch })
      .addressBookHome()
      .catch((e: unknown) => e);
    expect(error).toBeInstanceOf(CardDavError);
    expect((error as CardDavError).isAuthFailure).toBe(true);
  });

  it('follows redirects within iCloud', async () => {
    const { fetch, requests } = fakeICloud({}, [
      (req) =>
        req.url === ROOT
          ? new Response(null, {
              status: 301,
              headers: { location: 'https://p42-contacts.icloud.com/' },
            })
          : undefined,
      (req) =>
        req.url === 'https://p42-contacts.icloud.com/'
          ? xmlResponse(
              '<multistatus xmlns="DAV:"><response><href>/</href><propstat><prop><current-user-principal><href>/123456/principal/</href></current-user-principal></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>',
            )
          : undefined,
      (req) =>
        req.url === 'https://p42-contacts.icloud.com/123456/principal/'
          ? xmlResponse(
              `<multistatus xmlns="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav"><response><href>/123456/principal/</href><propstat><prop><card:addressbook-home-set><href>/123456/carddav/</href></card:addressbook-home-set></prop><status>HTTP/1.1 200 OK</status></propstat></response></multistatus>`,
            )
          : undefined,
    ]);
    expect(await new CardDavClient(credentials, { fetch }).addressBookHome()).toBe(HOME);
    expect(requests.map((r) => r.url)).toEqual([
      ROOT,
      'https://p42-contacts.icloud.com/',
      'https://p42-contacts.icloud.com/123456/principal/',
    ]);
  });

  it('never sends credentials off iCloud, even after a redirect', async () => {
    const { fetch, requests } = fakeICloud({}, [
      (req) =>
        req.url === ROOT
          ? new Response(null, { status: 302, headers: { location: 'https://evil.example/' } })
          : undefined,
    ]);
    await expect(new CardDavClient(credentials, { fetch }).addressBookHome()).rejects.toThrow(
      'Refusing to send credentials to https://evil.example',
    );
    expect(requests).toHaveLength(1);
  });

  it.each([
    'http://contacts.icloud.com/',
    'https://icloud.com.evil.example/',
    'https://contacts.icloud.com.evil.example/',
    'not a url',
  ])('refuses %s', (url) => {
    expect(() => assertICloudUrl(url)).toThrow(CardDavError);
  });
});
