import { afterAll, afterEach, beforeAll, beforeEach, describe, expect } from 'vitest';
import { fixture } from '../fixtures.js';
import { itWith } from './areas.js';
import { connect, type ToolAnswer } from './client.js';
import { APPLE_ID, FakeICloud, PASSWORD, sampleContents } from './icloud.js';
import { stored } from './normalise.js';
import { ServerUnderTest } from './server.js';

/**
 * What the calendar, contacts and account tools answer, asked over HTTP the way Claude does. The
 * answers are stored in `test/fixtures/blackbox` and both servers must give them.
 */
const icloud = new FakeICloud();
let server: ServerUnderTest;
let call: (name: string, args?: Record<string, unknown>) => Promise<ToolAnswer>;
let close: () => Promise<void>;

beforeAll(async () => {
  await icloud.start();
  server = await ServerUnderTest.start(icloud, {
    READ_CALLS_PER_MINUTE: '1000',
    WRITE_CALLS_PER_MINUTE: '1000',
  });
}, 40_000);
beforeEach(async () => {
  icloud.reset(sampleContents());
  const connection = await connect(server.url);
  call = connection.call;
  close = () => connection.client.close();
});
afterEach(() => close());
afterAll(async () => {
  await server.stop();
  await icloud.stop();
  expect(server.output).not.toContain(PASSWORD);
  expect(server.output).not.toContain(APPLE_ID);
});

const file = (name: string) => `../fixtures/blackbox/${name}.json`;
const december = { start: '2026-11-30', end: '2026-12-31', timeZone: 'Europe/London' };

const reads: [string, string, Record<string, unknown>][] = [
  ['list-calendars', 'calendar_list_calendars', {}],
  ['list-events', 'calendar_list_events', december],
  ['list-events-own-zones', 'calendar_list_events', { start: '2026-11-01', end: '2026-12-10' }],
  ['list-events-limit', 'calendar_list_events', { ...december, limit: 2 }],
  ['list-events-one-calendar', 'calendar_list_events', { ...december, calendarIds: ['home'] }],
  ['list-events-no-such-calendar', 'calendar_list_events', { ...december, calendarIds: ['nope'] }],
  ['list-events-backwards', 'calendar_list_events', { start: '2026-12-02', end: '2026-12-01' }],
  ['search-events', 'calendar_search_events', { ...december, query: 'standup' }],
  [
    'free-slots',
    'calendar_find_free_slots',
    { start: '2026-12-03', end: '2026-12-08', durationMinutes: 60, timeZone: 'Europe/London' },
  ],
  [
    'get-event',
    'calendar_get_event',
    { eventId: 'ABC-DEF/single.ics', myEmails: ['sam@example.com'] },
  ],
  ['get-series', 'calendar_get_event', { eventId: 'home/weekly.ics' }],
  ['get-event-missing', 'calendar_get_event', { eventId: 'home/nope.ics' }],
  ['get-event-outside', 'calendar_get_event', { eventId: '../x/single.ics' }],
  ['search-contacts', 'contacts_search_contacts', { query: 'jane' }],
  ['search-contacts-phone', 'contacts_search_contacts', { query: '07700 900123' }],
  ['search-contacts-none', 'contacts_search_contacts', { query: 'zebra' }],
  ['get-contact', 'contacts_get_contact', { contactId: 'card/jane.vcf' }],
  ['get-contact-missing', 'contacts_get_contact', { contactId: 'card/nope.vcf' }],
  ['identity', 'account_get_identity', {}],
  ['diagnose-dav', 'account_diagnose_dav', {}],
];

describe('reading', () => {
  for (const [name, tool, args] of reads) {
    itWith(tool)(name, async () => {
      const answer = await call(tool, args);
      await expect(
        stored(answer.isError ? { error: answer.text } : { result: answer.result }),
      ).toMatchFileSnapshot(file(name));
      // Successful results say the same thing as text and as structured content.
      if (!answer.isError) expect(JSON.parse(answer.text)).toEqual(answer.result);
      expect(icloud.writes).toEqual([]);
    });
  }
});

/** The one audit line logged after the first `before`, without what every log line carries. */
async function lastAudit(before: number) {
  // It comes through a pipe, so it can arrive after the answer does.
  await expect.poll(() => server.logged('audit').length).toBe(before + 1);
  const { audit, tool, outcome, client, target } = server.logged('audit').at(-1) ?? {};
  return { audit, tool, outcome, client, target };
}

/** Two steps, one stored file: the preview, the result and what iCloud then holds. */
async function write(name: string, tool: string, args: Record<string, unknown>) {
  const before = server.logged('audit').length;
  const preview = await call(tool, args);
  expect(preview.text).not.toBe('');
  expect(icloud.writes).toEqual([]);
  if (preview.isError) {
    await expect(stored({ refused: preview.text })).toMatchFileSnapshot(file(name));
    return;
  }
  const { confirmToken } = preview.result;
  const done = await call(tool, { ...args, confirmToken });
  expect(done.isError, done.text).toBe(false);
  expect(icloud.writes).toHaveLength(1);
  const [request] = icloud.writes;

  const again = await call(tool, { ...args, confirmToken });
  expect(again.result.status).not.toBe('done');
  expect(icloud.writes).toHaveLength(1);

  await expect(
    stored({
      preview: preview.result,
      done: done.result,
      again: again.isError ? again.text : again.result,
      sent: {
        method: request?.method,
        path: request?.path,
        ifMatch: request?.headers['if-match'],
        ifNoneMatch: request?.headers['if-none-match'],
        contentType: request?.headers['content-type'],
        body: request?.body.split('\r\n'),
      },
      audit: await lastAudit(before),
    }),
  ).toMatchFileSnapshot(file(name));
}

const HOSTED = fixture('ical/single-event.ics')
  .replace('mailto:jo@example.com', 'mailto:owner@example.com')
  .replace('UID:single-1', 'UID:hosted-1');
const INVITATION = fixture('ical/single-event.ics').replace(
  'mailto:sam@example.com',
  'mailto:owner@example.com',
);

const writes: [string, string, Record<string, unknown>][] = [
  [
    'create-event',
    'calendar_create_event',
    {
      calendarId: 'home',
      title: 'Lunch, with Zoë; maybe',
      start: '2026-12-15T12:30',
      end: '2026-12-15T13:30',
      timeZone: 'Europe/London',
      location: 'Café\nHigh Street',
      description: 'A long note that has to be folded over more than one line, naïvely: 🎉🎉🎉🎉',
      alarmMinutesBefore: [15],
    },
  ],
  [
    'create-series',
    'calendar_create_event',
    {
      calendarId: 'home',
      title: 'Bins',
      start: '2026-12-15',
      allDay: true,
      recurrenceRule: 'FREQ=WEEKLY;COUNT=5',
    },
  ],
  [
    'create-in-read-only-calendar',
    'calendar_create_event',
    { calendarId: 'ABC-DEF', title: 'No', start: '2026-12-15T12:30:00Z' },
  ],
  [
    'update-series',
    'calendar_update_event',
    { eventId: 'home/weekly.ics', title: 'Stand-up', location: 'Room 2' },
  ],
  [
    'update-occurrence',
    'calendar_update_event',
    {
      eventId: 'home/weekly.ics',
      recurrenceId: '2026-12-07T09:30:00Z',
      start: '2026-12-07T15:00',
      timeZone: 'Europe/London',
    },
  ],
  ['update-hosted', 'calendar_update_event', { eventId: 'home/hosted.ics', title: 'Moved' }],
  ['update-someone-elses', 'calendar_update_event', { eventId: 'home/invite.ics', title: 'Mine' }],
  ['delete-event', 'calendar_delete_event', { eventId: 'home/allday.ics' }],
  [
    'delete-occurrence',
    'calendar_delete_event',
    { eventId: 'home/weekly.ics', recurrenceId: '2026-12-07T09:30:00Z' },
  ],
  [
    'answer-invitation',
    'calendar_respond_to_invitation',
    { eventId: 'home/invite.ics', response: 'accepted' },
  ],
  [
    'create-contact',
    'contacts_create_contact',
    {
      given: 'Zoë',
      family: "O'Neil",
      organization: 'Acme, Ltd',
      emails: [{ label: 'work', value: 'zoe@example.com' }],
      phones: [{ label: 'mobile', value: '+44 7700 900999' }],
      birthday: '1990-05-17',
      note: 'Line one\nLine two',
    },
  ],
  [
    'update-contact',
    'contacts_update_contact',
    { contactId: 'card/jane.vcf', jobTitle: 'Director', note: null },
  ],
];

describe('writing', () => {
  for (const [name, tool, args] of writes) {
    itWith(tool)(name, async () => {
      icloud.events.put('home/hosted.ics', HOSTED);
      icloud.events.put('home/invite.ics', INVITATION);
      await write(name, tool, args);
    });
  }

  itWith('calendar_update_event')(
    'shows a new preview when the item changed after the first',
    async () => {
      const args = { eventId: 'home/weekly.ics', title: 'Stand-up' };
      const first = await call('calendar_update_event', args);
      const { data } = icloud.events.items.get('home/weekly.ics') ?? { data: '' };
      icloud.events.put('home/weekly.ics', data);
      const { confirmToken } = first.result;
      const second = await call('calendar_update_event', { ...args, confirmToken });
      expect(second.result.status).toBe('changed');
      expect(icloud.writes).toEqual([]);
    },
  );

  itWith('calendar_delete_event')('shows a new preview when the arguments changed', async () => {
    const { result } = await call('calendar_delete_event', { eventId: 'home/weekly.ics' });
    const other = await call('calendar_delete_event', {
      eventId: 'home/allday.ics',
      confirmToken: result.confirmToken,
    });
    expect(other.result.status).toBe('changed');
    expect(icloud.writes).toEqual([]);
  });

  itWith('calendar_delete_event')(
    'does not say a write failed when iCloud may have done it',
    async () => {
      const args = { eventId: 'home/allday.ics' };
      const before = server.logged('audit').length;
      const { result } = await call('calendar_delete_event', args);
      icloud.intercept = ({ method }) => (method === 'DELETE' ? { status: 504 } : undefined);
      const { confirmToken } = result;
      const answer = await call('calendar_delete_event', { ...args, confirmToken });
      expect(answer.isError).toBe(true);
      await expect(stored({ error: answer.text })).toMatchFileSnapshot(file('unconfirmed-write'));
      expect(await lastAudit(before)).toMatchObject({ outcome: 'failed' });
    },
  );
});

describe('following changes', () => {
  itWith('account_list_changes', 'calendar_delete_event')(
    'reports what was added, changed and removed since the cursor',
    async () => {
      const args = { mail: false, timeZone: 'Europe/London' };
      const baseline = await call('account_list_changes', args);
      icloud.events.put('home/new.ics', fixture('ical/utc-event.ics'));
      await call('calendar_delete_event', { eventId: 'home/allday.ics' }).then(({ result }) =>
        call('calendar_delete_event', {
          eventId: 'home/allday.ics',
          confirmToken: result.confirmToken,
        }),
      );
      const { cursor } = baseline.result;
      const changes = await call('account_list_changes', { ...args, cursor });
      await expect(
        stored({ baseline: baseline.result, changes: changes.result }),
      ).toMatchFileSnapshot(file('changes'));
    },
  );
});
