import { vtimezoneLines } from '../../src/tools/calendar/vtimezone.js';
import type { ParityCase } from './protocol.js';
import type { Random } from './random.js';
import { recurSeries } from './recurrence.js';

const DAYS = ['MO', 'TU', 'WE', 'TH', 'FR', 'SA', 'SU'] as const;

type Kind = 'date' | 'floating' | 'utc' | 'zoned';

interface Start {
  kind: Kind;
  /** The wall clock, held as if it were UTC. */
  at: Date;
}

/** Dates where calendars go wrong: month ends, leap days, year ends and clock changes. */
const AWKWARD_DATES = [
  '2024-02-29',
  '2026-01-29',
  '2026-01-30',
  '2026-01-31',
  '2026-03-28',
  '2026-03-29',
  '2026-10-25',
  '2026-11-01',
  '2026-12-28',
  '2026-12-31',
  '2027-01-01',
  '2027-01-04',
  '2020-12-31',
  '1997-09-02',
];

function randomStart(random: Random, kinds: readonly Kind[]): Start {
  const day = random.chance(0.4)
    ? Date.parse(random.pick(AWKWARD_DATES))
    : Date.UTC(random.int(1995, 2030), 0, random.int(1, 366));
  const kind = random.pick(kinds);
  if (kind === 'date') return { kind, at: new Date(day) };
  const minutes = random.chance(0.2)
    ? random.pick([0, 30, 60, 90, 120, 150, 1410, 1439])
    : random.int(0, 95) * 15;
  return { kind, at: new Date(day + minutes * 60_000) };
}

const isoDate = (d: Date) => d.toISOString().slice(0, 10);
const isoOf = (s: Start) =>
  s.kind === 'date'
    ? isoDate(s.at)
    : `${s.at.toISOString().slice(0, 19)}${s.kind === 'utc' ? 'Z' : ''}`;
const basic = (iso: string) => iso.replace(/[-:]/g, '');

const signed = (random: Random, max: number, negative: number) =>
  random.int(1, max) * (random.chance(negative) ? -1 : 1);

const numbers = (random: Random, count: number, make: () => number) =>
  [...new Set(Array.from({ length: random.int(1, count) }, make))].join(',');

const weekdays = (random: Random) => random.sample(DAYS, random.int(1, 4)).join(',');

const nthWeekdays = (random: Random, max: number) =>
  random
    .sample(DAYS, random.int(1, 2))
    .map((day) => `${signed(random, max, 0.3)}${day}`)
    .join(',');

/** COUNT, UNTIL or neither. UNTIL is written in every form seen in the wild, right or not. */
function ending(random: Random, start: Start): string[] {
  const roll = random.next();
  if (roll < 0.35) return [`COUNT=${random.int(1, 25)}`];
  if (roll > 0.75) return [];
  const until = new Date(start.at.getTime() + random.int(0, 900) * 86_400_000);
  const date = basic(isoDate(until));
  const local = basic(until.toISOString().slice(0, 19));
  const forms =
    start.kind === 'date' ? [date, date, `${local}Z`, local] : [`${local}Z`, local, date];
  return [`UNTIL=${random.pick(forms)}`];
}

/** A rule like the ones calendar apps write. None of these can loop without an occurrence. */
function everydayRule(random: Random, start: Start): string[] {
  const day = start.at.getUTCDate();
  const month = start.at.getUTCMonth() + 1;
  const body = random.pick<() => string[]>([
    () => ['FREQ=DAILY'],
    () => ['FREQ=DAILY', `BYDAY=${weekdays(random)}`],
    () => ['FREQ=WEEKLY'],
    () => ['FREQ=WEEKLY', `BYDAY=${weekdays(random)}`],
    () => ['FREQ=WEEKLY', 'BYDAY=MO,TU,WE,TH,FR'],
    () => ['FREQ=MONTHLY'],
    () => ['FREQ=MONTHLY', `BYMONTHDAY=${random.pick([day, 1, 15, 28, 29, 30, 31, -1])}`],
    () => ['FREQ=MONTHLY', `BYMONTHDAY=${numbers(random, 3, () => random.int(1, 28))}`],
    () => ['FREQ=MONTHLY', `BYDAY=${signed(random, 4, 0.3)}${random.pick(DAYS)}`],
    () => ['FREQ=MONTHLY', `BYDAY=${random.pick([5, -1])}${random.pick(DAYS)}`],
    () => [
      'FREQ=MONTHLY',
      `BYDAY=${random.pick(['MO,TU,WE,TH,FR', 'SA,SU', 'SU,MO,TU,WE,TH,FR,SA'])}`,
      `BYSETPOS=${random.pick([1, 2, 3, 4, -1, -2])}`,
    ],
    () => ['FREQ=YEARLY'],
    () => ['FREQ=YEARLY', `BYMONTH=${numbers(random, 3, () => random.int(1, 12))}`],
    () => ['FREQ=YEARLY', `BYMONTH=${month}`, `BYMONTHDAY=${Math.min(day, 28)}`],
    () => [
      'FREQ=YEARLY',
      `BYMONTH=${random.int(1, 12)}`,
      `BYDAY=${signed(random, 4, 0.3)}${random.pick(DAYS)}`,
    ],
  ])();
  if (random.chance(0.35)) body.push(`INTERVAL=${random.int(1, 6)}`);
  if (random.chance(0.25)) body.push(`WKST=${random.pick(['SU', 'MO', 'SA'])}`);
  return [...body, ...ending(random, start)];
}

/** Any mix of parts, including ones the RFC forbids or that can never happen. */
function wildRule(random: Random, start: Start): string[] {
  const freq = random.pick([
    ...['YEARLY', 'YEARLY', 'YEARLY', 'MONTHLY', 'MONTHLY', 'MONTHLY', 'WEEKLY', 'WEEKLY'],
    ...['DAILY', 'DAILY', 'HOURLY', 'MINUTELY', 'SECONDLY'],
  ]);
  const parts: Record<string, () => string> = {
    BYMONTH: () => numbers(random, 4, () => random.int(1, 12)),
    BYMONTHDAY: () => numbers(random, 4, () => signed(random, 31, 0.3)),
    BYDAY: () => (random.chance(0.5) ? weekdays(random) : nthWeekdays(random, 5)),
    BYYEARDAY: () => numbers(random, 3, () => signed(random, 366, 0.3)),
    BYWEEKNO: () => numbers(random, 3, () => signed(random, 53, 0.2)),
    BYHOUR: () => numbers(random, 3, () => random.int(0, 23)),
    BYMINUTE: () => numbers(random, 3, () => random.int(0, 59)),
    BYSETPOS: () => numbers(random, 2, () => signed(random, 5, 0.4)),
  };
  const names = random.sample(Object.keys(parts), random.int(1, 3));
  const rule = [`FREQ=${freq}`, ...names.map((name) => `${name}=${parts[name]?.() ?? ''}`)];
  if (random.chance(0.4)) rule.push(`INTERVAL=${random.int(1, 13)}`);
  if (random.chance(0.3)) rule.push(`WKST=${random.pick(DAYS)}`);
  return [...rule, ...ending(random, start)];
}

/** Rules that aren't rules, or only just. */
const BROKEN_RULES = [
  '',
  'FREQ=FORTNIGHTLY',
  'INTERVAL=2',
  'FREQ=DAILY;COUNT=0',
  'FREQ=DAILY;COUNT=-1',
  'FREQ=DAILY;INTERVAL=0;COUNT=3',
  'FREQ=DAILY;INTERVAL=-2;COUNT=3',
  'FREQ=DAILY;COUNT=abc',
  'FREQ=DAILY;COUNT=3;UNTIL=20270101T000000Z',
  'FREQ=DAILY;UNTIL=never',
  'FREQ=WEEKLY;BYDAY=XX',
  'FREQ=WEEKLY;BYDAY=1MO;COUNT=3',
  'FREQ=WEEKLY;BYDAY=;COUNT=3',
  'FREQ=WEEKLY;WKST=XX;COUNT=3',
  'FREQ=MONTHLY;BYMONTHDAY=0;COUNT=3',
  'FREQ=MONTHLY;BYMONTHDAY=32;COUNT=3',
  'FREQ=YEARLY;BYMONTH=13;COUNT=3',
  'FREQ=DAILY;COUNT=3;X-NOTE=hi',
  'freq=daily;count=3',
  'FREQ=DAILY;COUNT=3;',
  'FREQ=DAILY;;COUNT=3',
  ' FREQ=DAILY;COUNT=3',
];

const partNames = (rule: string) =>
  rule
    .split(';')
    .map((part, i) => (i === 0 ? part : (part.split('=')[0] ?? '')))
    .sort();

export function ruleCase(random: Random, id: string): ParityCase {
  const start = randomStart(random, ['floating', 'floating', 'date', 'utc']);
  const roll = random.next();
  const [tag, rule] =
    roll < 0.55
      ? ['everyday', everydayRule(random, start).join(';')]
      : roll < 0.97
        ? ['wild', wildRule(random, start).join(';')]
        : ['broken', random.pick(BROKEN_RULES)];
  return {
    id,
    op: 'recur.rule',
    input: { start: isoOf(start), rule, limit: 40 },
    tags: [tag, ...partNames(rule)],
  };
}

const ZONES = ['Europe/London', 'America/New_York', 'Australia/Lord_Howe', 'Asia/Kolkata'];

/** How one series writes its times. */
interface Style {
  start: Start;
  /** Zone parameter for DTSTART and friends, e.g. `;TZID=Europe/London`. */
  param: string;
  vtimezone: string[];
  zone: string | null;
}

function randomStyle(random: Random): Style {
  const start = randomStart(random, ['zoned', 'zoned', 'zoned', 'date', 'utc', 'floating']);
  if (start.kind === 'date') return { start, param: ';VALUE=DATE', vtimezone: [], zone: null };
  if (start.kind !== 'zoned') return { start, param: '', vtimezone: [], zone: null };
  const zone = random.pick(ZONES);
  const year = start.at.getUTCFullYear();
  const lines = vtimezoneLines(zone, year, year + 8);
  // Google leaves the VTIMEZONE out at times, and Outlook uses names of its own.
  const form = random.pick(['full', 'full', 'missing', 'outlook']);
  if (form === 'missing') return { start, param: `;TZID=${zone}`, vtimezone: [], zone };
  if (form === 'full') return { start, param: `;TZID=${zone}`, vtimezone: lines, zone };
  const name = 'Custom Standard Time';
  const renamed = lines.map((line) => (line.startsWith('TZID:') ? `TZID:${name}` : line));
  return { start, param: `;TZID=${name}`, vtimezone: renamed, zone };
}

/** `iso` moved by `minutes`, keeping its form (date, floating or UTC). */
function shift(iso: string, minutes: number): string {
  const utc = iso.endsWith('Z');
  const isDate = iso.length === 10;
  const at = new Date(Date.parse(isDate || utc ? iso : `${iso}Z`) + minutes * 60_000);
  return isDate ? isoDate(at) : `${at.toISOString().slice(0, 19)}${utc ? 'Z' : ''}`;
}

/** The lines after BEGIN:VEVENT that say when it is. */
function timing(random: Random, style: Style, startIso: string): string[] {
  const isDate = startIso.length === 10;
  const lines = [`DTSTART${style.param}:${basic(startIso)}`];
  const roll = random.next();
  if (roll < 0.6) {
    const length = isDate ? 1440 * random.int(1, 3) : random.pick([15, 30, 60, 90, 1440, 2000]);
    lines.push(`DTEND${style.param}:${basic(shift(startIso, length))}`);
  } else if (roll < 0.85) {
    lines.push(`DURATION:${isDate ? 'P1D' : random.pick(['PT45M', 'PT1H', 'P1D', 'PT36H'])}`);
  }
  return lines;
}

const vevent = (lines: string[]) => [
  'BEGIN:VEVENT',
  'UID:series-1',
  'DTSTAMP:20261201T000000Z',
  ...lines,
  'END:VEVENT',
];

/** Lines that spoil one event, by the property they replace. */
const BROKEN_LINES: readonly (readonly [name: string, line: string])[] = [
  ['DTSTART', 'DTSTART:never'],
  ['DTSTART', 'X-NO-START:1'],
  ['DTSTART', 'DTSTART:20261340T250000'],
  ['DTEND', 'DTEND:never'],
  ['DURATION', 'DURATION:soon'],
  ['RRULE', 'RRULE:FREQ=FORTNIGHTLY'],
  ['EXDATE', 'EXDATE:never'],
  ['RDATE', 'RDATE:never'],
  ['RECURRENCE-ID', 'RECURRENCE-ID:never'],
  ['UID', 'X-NO-UID:1'],
];

/** A series with exceptions, extra dates and changed occurrences, most aimed at real ones. */
function series(random: Random): { ics: string; tags: string[]; starts: string[] } {
  const style = randomStyle(random);
  const startIso = isoOf(style.start);
  const tags: string[] = [style.start.kind];
  const master = [...timing(random, style, startIso), 'SUMMARY:Series'];
  const rule = everydayRule(random, style.start).join(';');
  master.push(`RRULE:${rule}`);
  if (random.chance(0.05)) {
    master.push(`RRULE:${everydayRule(random, style.start).join(';')}`);
    tags.push('two rules');
  }

  const calendar = (...events: string[][]) =>
    ['BEGIN:VCALENDAR', 'VERSION:2.0', ...style.vtimezone, ...events.flat(), 'END:VCALENDAR', '']
      .join('\r\n')
      .replace(/^(.{70})(.+)$/gm, '$1\r\n $2');

  // Ask the series for its own dates, so exceptions and overrides land on occurrences.
  const plain = recurSeries({ ics: calendar(vevent(master)), limit: 25 });
  const starts = plain.occurrences.map((o) => o.start);
  const targets = starts.length > 0 ? starts : [startIso];

  if (random.chance(0.5)) {
    const hits = random.sample(targets, random.int(1, 4));
    if (random.chance(0.3)) hits.push(shift(random.pick(targets), 60 * 24 * 400));
    if (startIso.length > 10 && random.chance(0.15)) {
      master.push(`EXDATE;VALUE=DATE:${basic((hits[0] ?? startIso).slice(0, 10))}`);
      tags.push('EXDATE as date');
    } else if (random.chance(0.5)) {
      master.push(`EXDATE${style.param}:${hits.map(basic).join(',')}`);
      tags.push('EXDATE list');
    } else {
      master.push(...hits.map((hit) => `EXDATE${style.param}:${basic(hit)}`));
      tags.push('EXDATE lines');
    }
  }
  if (random.chance(0.25)) {
    const extra = Array.from({ length: random.int(1, 3) }, () =>
      random.chance(0.2)
        ? random.pick(targets)
        : shift(random.pick(targets), 1440 * random.int(-3, 9)),
    );
    master.push(`RDATE${style.param}:${extra.map(basic).join(',')}`);
    tags.push('RDATE');
  }

  const overrides: string[][] = [];
  if (random.chance(0.5)) {
    for (const [i, target] of random.sample(targets, random.int(1, 3)).entries()) {
      const isDate = target.length === 10;
      const moved = shift(
        target,
        isDate ? 1440 * random.int(-2, 5) : random.pick([-90, 0, 0, 30, 90, 1440, 60_000]),
      );
      const range = random.chance(0.1) ? ';RANGE=THISANDFUTURE' : '';
      if (range) tags.push('THISANDFUTURE');
      overrides.push(
        vevent([
          `RECURRENCE-ID${style.param}${range}:${basic(target)}`,
          ...timing(random, style, moved),
          `SUMMARY:Changed ${i + 1}`,
        ]),
      );
    }
    tags.push('override');
  }
  const events = [vevent(master), ...overrides];
  if (random.chance(0.08)) {
    const [name, line] = random.pick(BROKEN_LINES);
    const event = random.pick(events);
    const at = event.findIndex((l) => l.startsWith(name));
    if (at >= 0) event[at] = line;
    tags.push(`broken ${name}`);
  }
  return { ics: calendar(...events), tags: [...tags, ...partNames(rule)], starts };
}

export function seriesCase(random: Random, id: string): ParityCase {
  const { ics, tags } = series(random);
  return { id, op: 'recur.series', input: { ics, limit: 40 }, tags };
}

export function expandCase(random: Random, id: string): ParityCase {
  const { ics, tags, starts } = series(random);
  const near = Date.parse((starts.length > 0 ? random.pick(starts) : '2026-06-01').slice(0, 10));
  const from = near - random.int(0, 20) * 86_400_000;
  const to = from + random.pick([1, 7, 31, 92]) * 86_400_000;
  const zones = ['UTC', ...ZONES, 'Pacific/Auckland'];
  return {
    id,
    op: 'calendar.expand',
    input: {
      ics,
      start: new Date(from).toISOString(),
      end: new Date(to).toISOString(),
      rangeTimeZone: random.pick(zones),
      ...(random.chance(0.4) ? { displayTimeZone: random.pick(zones) } : {}),
    },
    tags,
  };
}
