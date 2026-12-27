import { vi } from 'vitest';
import type { FetchFn } from '../../src/tools/calendar/caldav.js';
import { ROOT, HOME, principalResponse, homeResponse, calendarsResponse } from './icloudXml.js';

export * from './icloudXml.js';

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
