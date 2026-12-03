import { describe, expect, it } from 'vitest';
import { AppleCredentials } from '../../src/auth/credentials.js';
import { CardDavClient, CardDavError, assertICloudUrl } from '../../src/tools/contacts/carddav.js';
import { BOOK, HOME, PRINCIPAL, ROOT, fakeICloud, xmlResponse } from './fakeICloud.js';
import { acme, jane } from './fixtures.js';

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

  it('lists cards with a Depth 1 PROPFIND, then fetches them with addressbook-multiget', async () => {
    const { fetch, requests } = fakeICloud({ 'jane.vcf': jane, 'acme.vcf': acme });
    const cards = await new CardDavClient(credentials, { fetch }).listCards(BOOK);
    expect(cards.map((c) => [c.url, c.etag])).toEqual([
      [`${BOOK}jane.vcf`, '"etag-1"'],
      [`${BOOK}acme.vcf`, '"etag-1"'],
    ]);
    // iCloud escapes each CR as &#13;: the card must come back as plain CRLF text.
    expect(cards[0]!.data).toBe(jane.trim());
    expect(cards[0]!.data).not.toContain('&#13;');
    const [listing, report] = requests.slice(-2);
    expect(listing).toMatchObject({ method: 'PROPFIND', url: BOOK });
    expect(listing!.headers.depth).toBe('1');
    expect(report).toMatchObject({ method: 'REPORT', url: BOOK });
    expect(report!.body).toContain('addressbook-multiget');
    expect(report!.body).toContain('<d:href>/123456/carddav/card/jane.vcf</d:href>');
    expect(report!.body).toContain('<d:href>/123456/carddav/card/acme.vcf</d:href>');
  });

  it('fetches large address books in batches of 100', async () => {
    const cards = Object.fromEntries(
      Array.from({ length: 230 }, (_, i) => [`c${i}.vcf`, jane.replace('jane-uid', `uid-${i}`)]),
    );
    const { fetch, requests } = fakeICloud(cards);
    const listed = await new CardDavClient(credentials, { fetch }).listCards(BOOK);
    expect(listed).toHaveLength(230);
    const reports = requests.filter((r) => r.method === 'REPORT');
    expect(reports.map((r) => r.body.match(/<d:href>/g)?.length)).toEqual([100, 100, 30]);
  });

  it('makes no REPORT for an empty address book', async () => {
    const { fetch, requests } = fakeICloud({});
    expect(await new CardDavClient(credentials, { fetch }).listCards(BOOK)).toEqual([]);
    expect(requests.some((r) => r.method === 'REPORT')).toBe(false);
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

describe('CardDavClient.putCard', () => {
  it('sends one conditional PUT and returns the new ETag', async () => {
    const { fetch, requests } = fakeICloud({ 'jane.vcf': jane });
    const client = new CardDavClient(credentials, { fetch });
    expect(await client.putCard(`${BOOK}jane.vcf`, jane, { etag: '"etag-1"' })).toBe('"etag-2"');
    const put = requests.find((r) => r.method === 'PUT');
    expect(put).toMatchObject({ url: `${BOOK}jane.vcf`, body: jane });
    expect(put?.headers).toMatchObject({ 'if-match': '"etag-1"', authorization: expectedAuth });
    expect(put?.headers['if-none-match']).toBeUndefined();
  });

  it.each([
    `${HOME}`,
    `${BOOK}`,
    'https://p42-contacts.icloud.com/999/carddav/card/x.vcf',
    `${BOOK}x.vcf?y=1`,
  ])('refuses to write to %s', async (url) => {
    const { fetch, requests } = fakeICloud();
    const client = new CardDavClient(credentials, { fetch });
    await expect(client.putCard(url, jane, { create: true })).rejects.toThrow(
      /outside your own address book/,
    );
    expect(requests.some((r) => r.method === 'PUT')).toBe(false);
  });

  it('refuses non-iCloud hosts before discovery', async () => {
    const { fetch, requests } = fakeICloud();
    const client = new CardDavClient(credentials, { fetch });
    await expect(
      client.putCard('https://evil.example/card/x.vcf', jane, { create: true }),
    ).rejects.toThrow(CardDavError);
    expect(requests).toHaveLength(0);
  });

  it('does not follow a redirect on a write', async () => {
    const { fetch, requests } = fakeICloud({}, [
      (req) =>
        req.method === 'PUT'
          ? new Response(null, { status: 307, headers: { location: `${BOOK}other.vcf` } })
          : undefined,
    ]);
    const client = new CardDavClient(credentials, { fetch });
    await expect(client.putCard(`${BOOK}x.vcf`, jane, { create: true })).rejects.toThrow(
      /redirected/,
    );
    expect(requests.filter((r) => r.method === 'PUT')).toHaveLength(1);
  });

  it('refuses to overwrite an existing card when creating', async () => {
    const { fetch } = fakeICloud({ 'jane.vcf': jane });
    const client = new CardDavClient(credentials, { fetch });
    await expect(client.putCard(`${BOOK}jane.vcf`, acme, { create: true })).rejects.toThrow(
      /already exists/,
    );
  });
});
