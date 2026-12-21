import { describe, expect, it, vi } from 'vitest';
import {
  expandEvents,
  expandFeed,
  feedOwnerOf,
  findEvent,
  myResponse,
  type Attendance,
  type FormatOptions,
} from '../../src/tools/calendar/events.js';
import {
  allDayEvent,
  floatingEvent,
  oldDailyEvent,
  orphanOccurrence,
  singleEvent,
  utcEvent,
  weeklyEvent,
} from './fixtures.js';

const source = { id: 'home/event.ics', calendarId: 'home', calendarName: 'Home' };
const utc: FormatOptions = { rangeTimeZone: 'UTC' };
const at = (iso: string) => Date.parse(iso);

const expand = (ics: string, start: string, end: string, options: FormatOptions = utc) =>
  expandEvents(ics, source, at(start), at(end), options).map((e) => e.event);

describe('expandEvents', () => {
  it('returns a timed event in its own zone, resolved through the VTIMEZONE', () => {
    const [event, ...rest] = expand(singleEvent, '2026-12-01T00:00:00Z', '2026-12-08T00:00:00Z');
    expect(rest).toHaveLength(0);
    expect(event).toEqual({
      id: 'home/event.ics',
      calendarId: 'home',
      calendarName: 'Home',
      uid: 'single-1',
      recurrenceId: null,
      recurring: false,
      title: 'Design review',
      start: '2026-12-03T09:00:00-05:00',
      end: '2026-12-03T10:00:00-05:00',
      allDay: false,
      timeZone: 'America/New_York',
      location: 'Room 4',
      status: 'confirmed',
      myResponse: null,
    });
  });

  it('converts to a display time zone when asked', () => {
    const [event] = expand(singleEvent, '2026-12-01T00:00:00Z', '2026-12-08T00:00:00Z', {
      rangeTimeZone: 'UTC',
      displayTimeZone: 'Europe/Paris',
    });
    expect(event?.start).toBe('2026-12-03T15:00:00+01:00');
    expect(event?.timeZone).toBe('America/New_York');
  });

  it('drops events outside the range, with an exclusive end', () => {
    expect(expand(singleEvent, '2026-12-03T15:00:00Z', '2026-12-04T00:00:00Z')).toEqual([]);
    expect(expand(singleEvent, '2026-12-03T00:00:00Z', '2026-12-03T14:00:00Z')).toEqual([]);
    expect(expand(singleEvent, '2026-12-03T14:59:00Z', '2026-12-03T15:00:00Z')).toHaveLength(1);
  });

  it('returns all-day events as dates with an exclusive end', () => {
    const [event] = expand(allDayEvent, '2026-12-06T00:00:00Z', '2026-12-07T00:00:00Z');
    expect(event).toMatchObject({
      start: '2026-12-05',
      end: '2026-12-07',
      allDay: true,
      timeZone: null,
    });
    expect(expand(allDayEvent, '2026-12-07T00:00:00Z', '2026-12-08T00:00:00Z')).toEqual([]);
  });

  it('reads all-day dates in the range time zone', () => {
    // 6 Dec 23:30 in Los Angeles is 7 Dec in UTC, so the event (ending 7 Dec 00:00) still overlaps.
    const options = { rangeTimeZone: 'America/Los_Angeles' };
    const events = expand(allDayEvent, '2026-12-07T07:00:00Z', '2026-12-07T08:00:00Z', options);
    expect(events).toHaveLength(1);
  });

  it('expands a weekly series with EXDATE and a moved occurrence', () => {
    const events = expand(weeklyEvent, '2026-11-01T00:00:00Z', '2026-12-01T00:00:00Z');
    expect(events.map((e) => [e.start, e.title, e.recurrenceId])).toEqual([
      ['2026-11-02T09:30:00+00:00', 'Standup', '2026-11-02T09:30:00Z'],
      ['2026-11-09T09:30:00+00:00', 'Standup', '2026-11-09T09:30:00Z'],
      ['2026-11-23T11:00:00+00:00', 'Standup (moved)', '2026-11-23T09:30:00Z'],
      ['2026-11-30T09:30:00+00:00', 'Standup', '2026-11-30T09:30:00Z'],
    ]);
    expect(events.every((e) => e.recurring && e.timeZone === 'Europe/London')).toBe(true);
  });

  it('handles DST in a TZID that has no VTIMEZONE in the file', () => {
    // COUNT=10 runs to 4 Jan; London is on GMT then. A summer series would show +01:00.
    const summer = weeklyEvent
      .replace(/20261102T/g, '20260601T')
      .replace(/20261116T/g, '20260615T')
      .replace(/20261123T/g, '20260622T');
    const [first] = expand(summer, '2026-06-01T00:00:00Z', '2026-06-02T00:00:00Z');
    expect(first?.start).toBe('2026-06-01T09:30:00+01:00');
    expect(first?.recurrenceId).toBe('2026-06-01T08:30:00Z');
  });

  it('walks long-running series to the requested range', () => {
    const events = expand(oldDailyEvent, '2026-12-03T00:00:00Z', '2026-12-05T00:00:00Z');
    expect(events.map((e) => e.start)).toEqual(['2026-12-03', '2026-12-04']);
    expect(events[0]?.recurrenceId).toBe('2026-12-03');
  });

  it('leaves floating times without an offset unless a display zone is set', () => {
    const [plain] = expand(floatingEvent, '2026-12-03T00:00:00Z', '2026-12-04T00:00:00Z');
    expect(plain).toMatchObject({ start: '2026-12-03T08:00:00', timeZone: null });

    // 08:00 in Tokyo is 23:00 UTC the day before.
    const [shown] = expand(floatingEvent, '2026-12-02T23:00:00Z', '2026-12-02T23:01:00Z', {
      rangeTimeZone: 'Asia/Tokyo',
      displayTimeZone: 'Asia/Tokyo',
    });
    expect(shown?.start).toBe('2026-12-03T08:00:00+09:00');
  });

  it('applies DURATION and labels UTC events', () => {
    const [event] = expand(utcEvent, '2026-12-03T00:00:00Z', '2026-12-04T00:00:00Z');
    expect(event).toMatchObject({
      start: '2026-12-03T14:00:00+00:00',
      end: '2026-12-03T14:45:00+00:00',
      timeZone: 'UTC',
    });
  });

  it('gives times in a zone with no IANA name their offset, across DST', () => {
    const outlook = singleEvent
      .replaceAll('America/New_York', 'Eastern Standard Time')
      .replace('SUMMARY:', 'RRULE:FREQ=MONTHLY;INTERVAL=6;COUNT=2\r\nSUMMARY:');
    const events = expand(outlook, '2026-12-01T00:00:00Z', '2027-07-01T00:00:00Z');
    expect(events.map((e) => [e.start, e.end, e.timeZone])).toEqual([
      ['2026-12-03T09:00:00-05:00', '2026-12-03T10:00:00-05:00', null],
      ['2027-06-03T09:00:00-04:00', '2027-06-03T10:00:00-04:00', null],
    ]);
    expect(findEvent(outlook, source, undefined, utc)?.start).toBe('2026-12-03T09:00:00-05:00');
  });

  it.each([
    ['RECURRENCE-ID', 'RECURRENCE-ID;TZID=Europe/London:20261123T093000', 'RECURRENCE-ID:never'],
    ['DTSTART', 'DTSTART;TZID=Europe/London:20261123T110000', 'DTSTART:never'],
  ])('keeps a series whose changed occurrence has a bad %s', (_name, line, bad) => {
    const onUnreadable = vi.fn();
    const ics = weeklyEvent.replace(line, bad);
    const events = expandEvents(ics, source, at('2026-11-01'), at('2026-12-01'), {
      ...utc,
      onUnreadable,
    });
    const starts = events.map((e) => e.event.start.slice(0, 10));
    expect(starts).toEqual(expect.arrayContaining(['2026-11-02', '2026-11-09', '2026-11-30']));
    expect(onUnreadable.mock.calls).toEqual([['Standup (moved)']]);
  });

  it('shows an override with no master as a single occurrence', () => {
    const [event] = expand(orphanOccurrence, '2026-12-04T00:00:00Z', '2026-12-05T00:00:00Z');
    expect(event).toMatchObject({
      title: 'Quarterly sync',
      recurring: true,
      recurrenceId: '2026-12-04T15:00:00Z',
      start: '2026-12-04T16:00:00+00:00',
    });
  });

  it('ignores data that is not iCalendar', () => {
    expect(expand('garbage', '2026-01-01T00:00:00Z', '2027-01-01T00:00:00Z')).toEqual([]);
  });
});

describe('findEvent', () => {
  it('returns full detail for a single event', () => {
    expect(findEvent(singleEvent, source, undefined, utc)).toEqual({
      id: 'home/event.ics',
      calendarId: 'home',
      calendarName: 'Home',
      uid: 'single-1',
      recurrenceId: null,
      recurring: false,
      title: 'Design review',
      start: '2026-12-03T09:00:00-05:00',
      end: '2026-12-03T10:00:00-05:00',
      allDay: false,
      timeZone: 'America/New_York',
      location: 'Room 4',
      status: 'confirmed',
      myResponse: null,
      description: 'Bring the mocks.\nAnd coffee.',
      url: 'https://example.com/meet',
      organizer: { name: 'Jo Bloggs', email: 'jo@example.com' },
      attendees: [
        { name: 'Alex', email: 'alex@example.com', role: 'req-participant', status: 'accepted' },
        { name: null, email: 'sam@example.com', role: 'opt-participant', status: 'needs-action' },
      ],
      recurrenceRule: null,
      availability: 'busy',
      categories: ['Work', 'Design'],
      alarms: [{ action: 'display', minutesBefore: 15, relativeTo: 'start', at: null }],
      attachments: [],
      created: '2026-11-01T12:00:00Z',
      lastModified: '2026-11-02T08:00:00Z',
    });
  });

  it('returns the series with its rule when no recurrenceId is given', () => {
    const event = findEvent(weeklyEvent, source, undefined, utc);
    expect(event).toMatchObject({
      title: 'Standup',
      start: '2026-11-02T09:30:00+00:00',
      recurrenceId: null,
      recurring: true,
      recurrenceRule: 'FREQ=WEEKLY;COUNT=10;BYDAY=MO',
    });
  });

  it('returns one occurrence, including a moved one', () => {
    expect(findEvent(weeklyEvent, source, '2026-11-30T09:30:00Z', utc)).toMatchObject({
      title: 'Standup',
      start: '2026-11-30T09:30:00+00:00',
      recurrenceRule: null,
    });
    expect(findEvent(weeklyEvent, source, '2026-11-23T09:30:00Z', utc)).toMatchObject({
      title: 'Standup (moved)',
      start: '2026-11-23T11:00:00+00:00',
    });
  });

  it('returns null for an occurrence that does not exist', () => {
    expect(findEvent(weeklyEvent, source, '2026-11-16T09:30:00Z', utc)).toBeNull();
    expect(findEvent(weeklyEvent, source, '2026-11-24T09:30:00Z', utc)).toBeNull();
  });

  it('marks transparent events as free', () => {
    expect(findEvent(allDayEvent, source, undefined, utc)?.availability).toBe('free');
  });

  it('reports events without STATUS as confirmed', () => {
    expect(findEvent(allDayEvent, source, undefined, utc)?.status).toBe('confirmed');
  });

  it('returns each alarm trigger, skipping Apple’s ACTION:NONE placeholder', () => {
    const ics = [
      'BEGIN:VCALENDAR',
      'VERSION:2.0',
      'BEGIN:VEVENT',
      'UID:alarms-1',
      'DTSTART:20261211T090000Z',
      'DTEND:20261211T100000Z',
      'STATUS:TENTATIVE',
      'BEGIN:VALARM',
      'ACTION:AUDIO',
      'TRIGGER:-P1D',
      'END:VALARM',
      'BEGIN:VALARM',
      'ACTION:DISPLAY',
      'TRIGGER;RELATED=END:PT5M',
      'END:VALARM',
      'BEGIN:VALARM',
      'ACTION:EMAIL',
      'TRIGGER;VALUE=DATE-TIME:20261210T180000Z',
      'END:VALARM',
      'BEGIN:VALARM',
      'ACTION:NONE',
      'TRIGGER;VALUE=DATE-TIME:19760401T005545Z',
      'END:VALARM',
      'END:VEVENT',
      'END:VCALENDAR',
      '',
    ].join('\r\n');
    const event = findEvent(ics, source, undefined, utc);
    expect(event?.status).toBe('tentative');
    expect(event?.alarms).toEqual([
      { action: 'audio', minutesBefore: 1440, relativeTo: 'start', at: null },
      { action: 'display', minutesBefore: -5, relativeTo: 'end', at: null },
      { action: 'email', minutesBefore: null, relativeTo: null, at: '2026-12-10T18:00:00Z' },
    ]);
  });
});

const invite = (attendees: string[], extra: string[] = []) =>
  [
    'BEGIN:VEVENT',
    `UID:${attendees.join('+')}-${extra.length}`,
    'DTSTAMP:20261101T000000Z',
    'DTSTART:20261203T140000Z',
    'DTEND:20261203T150000Z',
    'SUMMARY:Meeting',
    ...extra,
    ...attendees.map((a) => `ATTENDEE;PARTSTAT=${a.split(':')[0]}:mailto:${a.split(':')[1]}`),
    'END:VEVENT',
  ].join('\r\n');

const feed = (header: string[], ...events: string[]) =>
  ['BEGIN:VCALENDAR', 'VERSION:2.0', ...header, ...events, 'END:VCALENDAR'].join('\r\n');

describe('myResponse', () => {
  const attendance = (over: Partial<Attendance>): Attendance => ({
    organizer: 'boss@example.com',
    attendees: [
      { email: 'me@example.com', status: 'tentative' },
      { email: 'other@example.com', status: 'accepted' },
    ],
    feedOwner: null,
    ...over,
  });
  const me = new Set(['me@example.com']);

  it('returns the owner’s reply', () => {
    expect(myResponse(attendance({}), me)).toBe('tentative');
  });

  it('is null for events without attendees, or when nobody matches', () => {
    expect(myResponse(attendance({ attendees: [] }), me)).toBeNull();
    expect(myResponse(attendance({}), new Set(['stranger@example.com']))).toBeNull();
  });

  it('says organizer when the owner sent it and is not an attendee', () => {
    expect(myResponse(attendance({ organizer: 'me@example.com', attendees: [] }), me)).toBeNull();
    expect(
      myResponse(
        attendance({
          organizer: 'me@example.com',
          attendees: [{ email: 'x@example.com', status: 'accepted' }],
        }),
        me,
      ),
    ).toBe('organizer');
  });

  it('matches a subscribed feed’s owner too', () => {
    expect(myResponse(attendance({ feedOwner: 'other@example.com' }), new Set())).toBe('accepted');
  });
});

describe('feed owner inference', () => {
  it('picks the one address invited to every event, as Google’s private feeds list it', () => {
    const ics = feed(
      [],
      invite(['TENTATIVE:work@example.com']),
      invite(['ACCEPTED:work@example.com', 'ACCEPTED:pal@example.com']),
    );
    expect(feedOwnerOf(ics)).toBe('work@example.com');
    const events = expandFeed(
      ics,
      { calendarId: 'sub', calendarName: 'Work' },
      at('2026-12-01T00:00:00Z'),
      at('2026-12-05T00:00:00Z'),
      utc,
    );
    expect(events.map((e) => myResponse(e.attendance, new Set()))).toEqual([
      'tentative',
      'accepted',
    ]);
  });

  it('uses X-WR-CALNAME to break a tie, and otherwise infers nobody', () => {
    const tied = [invite(['ACCEPTED:a@example.com', 'DECLINED:b@example.com'])];
    expect(feedOwnerOf(feed(['X-WR-CALNAME:b@example.com'], ...tied))).toBe('b@example.com');
    expect(feedOwnerOf(feed(['X-WR-CALNAME:Work'], ...tied))).toBeNull();
    expect(
      feedOwnerOf(feed([], invite(['ACCEPTED:a@example.com']), invite(['ACCEPTED:b@example.com']))),
    ).toBeNull();
    expect(feedOwnerOf(feed([], invite([])))).toBeNull();
  });

  it('infers nobody when the address could be a guest the owner always invites', () => {
    const guest = ['DECLINED:guest@example.com'];
    const from = (who: string) => [`ORGANIZER:mailto:${who}@example.com`];
    const second = (event: string) => event.replace('UID:', 'UID:2-');
    // One invitation says nothing, and neither does its changed occurrence (same UID).
    expect(feedOwnerOf(feed([], invite(guest)))).toBeNull();
    expect(feedOwnerOf(feed([], invite(guest), invite(guest)))).toBeNull();
    // Always the same sender: the owner could be either of them.
    const same = [invite(guest, from('host')), second(invite(guest, from('host')))];
    expect(feedOwnerOf(feed([], ...same))).toBeNull();
    expect(feedOwnerOf(feed(['X-WR-CALNAME:guest@example.com'], ...same))).toBe(
      'guest@example.com',
    );
    // Different senders, or an owner who is their own guest.
    const mixed = [invite(guest, from('host')), second(invite(guest, from('boss')))];
    expect(feedOwnerOf(feed([], ...mixed))).toBe('guest@example.com');
    expect(feedOwnerOf(feed(['X-WR-CALNAME:host@example.com'], ...mixed))).toBeNull();
    const own = [invite(guest, from('guest')), second(invite(guest, from('guest')))];
    expect(feedOwnerOf(feed([], ...own))).toBe('guest@example.com');
  });

  it('treats an attendee without PARTSTAT as not answered', () => {
    const ics = feed([], invite([], ['ATTENDEE:mailto:Me@Example.com']));
    const [event] = expandFeed(
      ics,
      { calendarId: 'sub', calendarName: null },
      at('2026-12-01T00:00:00Z'),
      at('2026-12-05T00:00:00Z'),
      utc,
    );
    expect(event && myResponse(event.attendance, new Set(['me@example.com']))).toBe('needs-action');
  });
});
