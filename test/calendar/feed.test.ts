import { describe, expect, it, vi } from 'vitest';
import {
  createFeedFetcher,
  FeedError,
  FeedUrl,
  httpsGet,
  isPublicAddress,
  normaliseFeedUrl,
  type HttpsGet,
} from '../../src/tools/calendar/feed.js';

const ICS = 'BEGIN:VCALENDAR\r\nVERSION:2.0\r\nEND:VCALENDAR\r\n';
const limits = { timeoutMs: 1000, maxBytes: 1024 };

describe('normaliseFeedUrl', () => {
  it('turns webcal, webcals and http into https', () => {
    expect(normaliseFeedUrl('webcal://example.com/a.ics?x=1')?.href).toBe(
      'https://example.com/a.ics?x=1',
    );
    expect(normaliseFeedUrl('webcals://example.com/a.ics')?.href).toBe('https://example.com/a.ics');
    expect(normaliseFeedUrl('http://example.com:8080/a.ics')?.href).toBe(
      'https://example.com:8080/a.ics',
    );
    expect(normaliseFeedUrl(' https://example.com/a.ics ')?.href).toBe('https://example.com/a.ics');
  });

  it('refuses other schemes and junk', () => {
    for (const raw of ['file:///etc/passwd', 'ftp://example.com/a.ics', 'not a url', '']) {
      expect(normaliseFeedUrl(raw)).toBeNull();
    }
  });
});

describe('isPublicAddress', () => {
  it('accepts public addresses', () => {
    for (const ip of ['8.8.8.8', '142.250.180.14', '2607:f8b0:4004:c07::64']) {
      expect(isPublicAddress(ip)).toBe(true);
    }
  });

  it('refuses private, loopback, link-local, metadata and mapped addresses', () => {
    for (const ip of [
      '127.0.0.1',
      '10.1.2.3',
      '172.16.0.1',
      '192.168.1.1',
      '169.254.169.254',
      '100.64.0.1',
      '0.0.0.0',
      '::1',
      '::',
      'fe80::1',
      'fd00::1',
      '::ffff:127.0.0.1',
      '::ffff:10.0.0.1',
      'not-an-ip',
    ]) {
      expect(isPublicAddress(ip)).toBe(false);
    }
  });
});

describe('FeedUrl', () => {
  it('redacts itself everywhere but .href', () => {
    const url = new FeedUrl('webcal://example.com/private-s3cr3t/basic.ics');
    expect(url.href).toContain('s3cr3t');
    expect(JSON.stringify({ url })).not.toContain('s3cr3t');
    expect(`${String(url)}`).not.toContain('s3cr3t');
  });
});

describe('httpsGet', () => {
  it('refuses literal private addresses without connecting', async () => {
    for (const url of ['https://127.0.0.1/a.ics', 'https://169.254.169.254/', 'https://[::1]/']) {
      await expect(httpsGet(new URL(url), limits)).rejects.toThrow(/not on the public internet/);
    }
  });

  it('refuses host names that resolve to private addresses', async () => {
    await expect(httpsGet(new URL('https://localhost:1/a.ics'), limits)).rejects.toThrow(
      /not on the public internet/,
    );
  });
});

describe('createFeedFetcher', () => {
  const feed = new FeedUrl('webcal://calendar.example.com/private-s3cr3t/basic.ics');

  it('fetches over https and returns the iCalendar text', async () => {
    const get = vi.fn<HttpsGet>().mockResolvedValue({ status: 200, location: null, body: ICS });
    expect(await createFeedFetcher({ get })(feed)).toBe(ICS);
    expect(get.mock.calls[0]?.[0].href).toBe(
      'https://calendar.example.com/private-s3cr3t/basic.ics',
    );
  });

  it('follows redirects, upgrading http hops to https', async () => {
    const get = vi
      .fn<HttpsGet>()
      .mockResolvedValueOnce({ status: 302, location: 'http://cdn.example.net/x.ics', body: '' })
      .mockResolvedValueOnce({ status: 301, location: '/y.ics', body: '' })
      .mockResolvedValueOnce({ status: 200, location: null, body: ICS });
    expect(await createFeedFetcher({ get })(feed)).toBe(ICS);
    expect(get.mock.calls.map(([url]) => url.href)).toEqual([
      'https://calendar.example.com/private-s3cr3t/basic.ics',
      'https://cdn.example.net/x.ics',
      'https://cdn.example.net/y.ics',
    ]);
  });

  it('refuses redirects to other schemes and endless redirects', async () => {
    const toFile = vi
      .fn<HttpsGet>()
      .mockResolvedValue({ status: 302, location: 'file:///etc/passwd', body: '' });
    await expect(createFeedFetcher({ get: toFile })(feed)).rejects.toThrow(/usable https URL/);

    const loop = vi
      .fn<HttpsGet>()
      .mockResolvedValue({ status: 302, location: 'https://a.example.com/', body: '' });
    await expect(createFeedFetcher({ get: loop })(feed)).rejects.toThrow(/Too many redirects/);
    expect(loop).toHaveBeenCalledTimes(6);
  });

  it('reports a redirect to an unparseable address as a feed error', async () => {
    const bad = vi
      .fn<HttpsGet>()
      .mockResolvedValue({ status: 302, location: 'https://[bad', body: '' });
    await expect(createFeedFetcher({ get: bad })(feed)).rejects.toThrow(FeedError);
    await expect(createFeedFetcher({ get: bad })(feed)).rejects.toThrow(/invalid address/);
  });

  it('reports HTTP errors and non-calendar bodies without the URL', async () => {
    const notFound = vi.fn<HttpsGet>().mockResolvedValue({ status: 404, location: null, body: '' });
    const html = vi
      .fn<HttpsGet>()
      .mockResolvedValue({ status: 200, location: null, body: '<html>Sign in</html>' });
    for (const get of [notFound, html]) {
      const error = await createFeedFetcher({ get })(feed).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(FeedError);
      expect((error as Error).message).not.toContain('s3cr3t');
      expect((error as Error).message).not.toContain('example.com');
    }
  });

  it('passes size and time limits to every request', async () => {
    const get = vi.fn<HttpsGet>().mockResolvedValue({ status: 200, location: null, body: ICS });
    await createFeedFetcher({ get, timeoutMs: 5, maxBytes: 10 })(feed);
    expect(get.mock.calls[0]?.[1]).toEqual({ timeoutMs: 5, maxBytes: 10 });
  });
});
