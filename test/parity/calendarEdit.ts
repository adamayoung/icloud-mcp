import { z } from 'zod';
import {
  CalendarEditError,
  newEventIcs,
  repliedIcs,
  updatedEventIcs,
  withoutOccurrence,
  type NewEvent,
} from '../../src/tools/calendar/edit.js';
import { expandEvents, findEvent } from '../../src/tools/calendar/events.js';
import { expandCase } from './generateRecurrence.js';
import type { ParityCase } from './protocol.js';
import type { Random } from './random.js';

const Input = z.object({
  change: z.enum(['create', 'update', 'cancel', 'reply']),
  ics: z.string().optional(),
  fields: z.record(z.string(), z.unknown()).optional(),
  recurrenceId: z.string().optional(),
  reply: z.enum(['accepted', 'tentative', 'declined']).optional(),
  zone: z.string(),
  now: z.string(),
});

const source = { id: 'home/event.ics', calendarId: 'home', calendarName: 'Home' };

/**
 * `calendar.edit`: the `.ics` a calendar write would PUT, or why it is refused. `refused` holds the
 * message the model sees; `error` stands for anything unexpected, whatever its text.
 */
export function calendarEdit(raw: unknown): unknown {
  const { change, ics = '', fields = {}, recurrenceId, reply, zone, now } = Input.parse(raw);
  const at = new Date(now);
  try {
    if (change === 'create') {
      const options = { uid: 'NEW-1', now: at, defaultZone: zone };
      return { ics: newEventIcs(fields as unknown as NewEvent, options) };
    }
    if (change === 'cancel') {
      return { ics: withoutOccurrence(ics, recurrenceId ?? '', zone, at) };
    }
    if (change === 'reply') {
      const me = new Set(['me@example.com']);
      return {
        ics: repliedIcs(ics, reply ?? 'accepted', { recurrenceId, floatingZone: zone, me }),
      };
    }
    const current = findEvent(ics, source, recurrenceId, { rangeTimeZone: zone });
    if (current === null) return { missing: true };
    return updatedEventIcs(ics, fields, {
      recurrenceId,
      floatingZone: zone,
      defaultZone: zone,
      current,
      now: at,
    });
  } catch (error) {
    return error instanceof CalendarEditError ? { refused: error.message } : { error: true };
  }
}

const NOW = '2026-12-03T12:00:00.000Z';
const ZONES = ['Europe/London', 'America/New_York', 'UTC', 'Asia/Kolkata'];
const TEXTS = [
  'Lunch, then work; maybe',
  'Line one\nLine two',
  'Back\\slash "quoted"',
  'Déjà vu ☕ 👩‍👩‍👧',
  'A long line that has to be folded because it goes on for more than seventy-five characters, twice over in fact, é included',
];
const RULES = [
  'FREQ=DAILY;COUNT=5',
  'FREQ=WEEKLY;BYDAY=MO,WE',
  'FREQ=MONTHLY;BYDAY=-1FR',
  'FREQ=YEARLY',
  'RRULE:FREQ=WEEKLY;INTERVAL=2',
  'FREQ=HOURLY',
  'every monday',
];

const iso = (ms: number) => new Date(ms).toISOString().slice(0, 19);

function editFields(random: Random, near: number, allDay: boolean): Record<string, unknown> {
  const start = near + random.pick([-1440, -60, 0, 30, 60, 1440, 2880, 10_080]) * 60_000;
  const time = (ms: number) =>
    allDay ? iso(ms).slice(0, 10) : `${iso(ms)}${random.pick(['', '', 'Z', '+05:30'])}`;
  const options: Record<string, () => unknown> = {
    title: () => random.pick(TEXTS),
    start: () => time(start),
    end: () => time(start + (allDay ? 2 : 1) * random.pick([30, 60, 1440]) * 60_000),
    allDay: () => random.chance(0.5),
    timeZone: () => random.pick(ZONES),
    location: () => (random.chance(0.3) ? null : random.pick(TEXTS)),
    description: () => (random.chance(0.3) ? null : random.pick(TEXTS)),
    availability: () => random.pick(['busy', 'free']),
    alarms: () => random.sample([0, 5, 15, 60, 1440, 10_080], random.int(0, 3)),
    recurrenceRule: () => (random.chance(0.25) ? null : random.pick(RULES)),
  };
  // Moves are where edits go wrong, so most cases have one.
  const names = new Set(random.sample(Object.keys(options), random.int(1, 3)));
  if (random.chance(0.6)) names.add('start');
  return Object.fromEntries([...names].map((name) => [name, options[name]?.()]));
}

const withGuests = (ics: string) =>
  ics.replace(
    /^SUMMARY:.*$/gm,
    (summary) =>
      `${summary}\nORGANIZER:mailto:host@example.com\n` +
      'ATTENDEE;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:me@example.com\n' +
      'ATTENDEE;CN="Smith, Jo";PARTSTAT=ACCEPTED:mailto:jo@example.com',
  );

export function editCase(random: Random, id: string): ParityCase {
  const zone = random.pick(ZONES);
  const base = { zone, now: NOW };
  const make = (input: Record<string, unknown>, tags: string[]): ParityCase => ({
    id,
    op: 'calendar.edit',
    input: { ...input, ...base },
    tags,
  });

  if (random.chance(0.15)) {
    const allDay = random.chance(0.3);
    const near = Date.UTC(2026, random.int(0, 11), random.int(1, 28), random.int(0, 23));
    const fields = editFields(random, near, allDay);
    const start = allDay ? iso(near).slice(0, 10) : iso(near);
    return make({ change: 'create', fields: { title: random.pick(TEXTS), start, ...fields } }, [
      'create',
      ...Object.keys(fields),
    ]);
  }

  const { input, tags = [] } = expandCase(random, id);
  const { ics, start, end } = input as { ics: string; start: string; end: string };
  const listed = expandEvents(ics, source, Date.parse(start), Date.parse(end), {
    rangeTimeZone: zone,
  }).map((e) => e.event);
  const target = listed.length > 0 && random.chance(0.6) ? random.pick(listed) : undefined;
  // Wall clock as if UTC, which is all a nearby time needs.
  const near = Date.parse(`${(target?.start ?? start).slice(0, 10)}T09:00:00Z`);
  const recurrenceId = target?.recurrenceId ?? undefined;
  const on = recurrenceId === undefined ? {} : { recurrenceId };
  const scope = recurrenceId === undefined ? 'whole series' : 'one occurrence';

  if (recurrenceId !== undefined && random.chance(0.25)) {
    return make({ change: 'cancel', ics, recurrenceId }, ['cancel', ...tags]);
  }
  if (random.chance(0.15)) {
    const reply = random.pick(['accepted', 'tentative', 'declined']);
    return make({ change: 'reply', ics: withGuests(ics), reply, ...on }, ['reply', scope, ...tags]);
  }
  const allDay = (target?.start ?? '').length === 10 || tags.includes('date');
  const fields = editFields(random, near, allDay);
  return make({ change: 'update', ics, fields, ...on }, [
    'update',
    scope,
    ...Object.keys(fields),
    ...tags,
  ]);
}
