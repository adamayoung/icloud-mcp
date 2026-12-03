import { offsetMinutes } from './time.js';

/**
 * Builds a VTIMEZONE for an IANA zone from the runtime's time zone data, so events we write can
 * use `DTSTART;TZID=Europe/London:...` (RFC 5545 needs a VTIMEZONE for every TZID, and a weekly
 * meeting written in UTC would drift by an hour at each DST change).
 *
 * Where the zone's transitions follow a yearly "nth (or last) weekday of a month" rule, as in
 * Europe, North America and Australia, the observances get an RRULE, the way Apple Calendar
 * writes them. Otherwise each transition in the years covered is listed with RDATE.
 */

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const WEEKDAYS = ['SU', 'MO', 'TU', 'WE', 'TH', 'FR', 'SA'] as const;

interface Transition {
  /** First instant (epoch ms) of the new offset. */
  epoch: number;
  /** Offsets from UTC, in minutes, before and after. */
  from: number;
  to: number;
}

/** Every offset change in `[start, end)`, found by daily sampling then bisecting to the minute. */
function transitionsBetween(zone: string, start: number, end: number): Transition[] {
  const found: Transition[] = [];
  let previous = offsetMinutes(start, zone);
  for (let t = start; t < end; t += DAY) {
    const next = Math.min(t + DAY, end);
    const offset = offsetMinutes(next, zone);
    if (offset === previous) continue;
    let lo = t;
    let hi = next;
    while (hi - lo > MINUTE) {
      const mid = lo + Math.floor((hi - lo) / 2 / MINUTE) * MINUTE;
      if (offsetMinutes(mid, zone) === previous) lo = mid;
      else hi = mid;
    }
    found.push({ epoch: hi, from: previous, to: offset });
    previous = offset;
  }
  return found;
}

const yearStart = (year: number) => Date.UTC(year, 0, 1);

/** Wall clock of the transition in the offset it leaves, as VTIMEZONE's DTSTART wants. */
function localBefore(t: Transition): Date {
  return new Date(t.epoch + t.from * MINUTE);
}

const pad = (n: number, width = 2) => String(Math.abs(n)).padStart(width, '0');

function formatLocal(d: Date): string {
  return (
    `${pad(d.getUTCFullYear(), 4)}${pad(d.getUTCMonth() + 1)}${pad(d.getUTCDate())}` +
    `T${pad(d.getUTCHours())}${pad(d.getUTCMinutes())}${pad(d.getUTCSeconds())}`
  );
}

function formatOffset(minutes: number): string {
  const sign = minutes < 0 ? '-' : '+';
  return `${sign}${pad(Math.trunc(Math.abs(minutes) / 60))}${pad(Math.abs(minutes) % 60)}`;
}

const kindOf = (t: Transition) => (t.to > t.from ? 'DAYLIGHT' : 'STANDARD');

interface YearlyRule {
  month: number;
  byDay: string;
}

/** The yearly rule every one of `transitions` (one per year) follows, if there is one. */
function yearlyRule(transitions: Transition[]): YearlyRule | null {
  const shapes = transitions.map((t) => {
    const local = localBefore(t);
    const day = local.getUTCDate();
    const month = local.getUTCMonth();
    const daysInMonth = new Date(Date.UTC(local.getUTCFullYear(), month + 1, 0)).getUTCDate();
    return {
      month: month + 1,
      weekday: WEEKDAYS[local.getUTCDay()] ?? null,
      nth: Math.ceil(day / 7),
      last: day + 7 > daysInMonth,
      time: local.getUTCHours() * 60 + local.getUTCMinutes(),
      from: t.from,
      to: t.to,
    };
  });
  const [first] = shapes;
  if (!first || first.weekday === null) return null;
  const same = shapes.every(
    (s) =>
      s.month === first.month &&
      s.weekday === first.weekday &&
      s.time === first.time &&
      s.from === first.from &&
      s.to === first.to,
  );
  if (!same) return null;
  if (shapes.every((s) => s.last)) return { month: first.month, byDay: `-1${first.weekday}` };
  if (shapes.every((s) => s.nth === first.nth)) {
    return { month: first.month, byDay: `${first.nth}${first.weekday}` };
  }
  return null;
}

function observance(kind: string, from: number, to: number, lines: string[]): string[] {
  return [
    `BEGIN:${kind}`,
    `TZOFFSETFROM:${formatOffset(from)}`,
    `TZOFFSETTO:${formatOffset(to)}`,
    ...lines,
    `END:${kind}`,
  ];
}

/** Observances following a yearly RRULE, or null when the zone doesn't follow one. */
function ruleObservances(zone: string, fromYear: number): string[] | null {
  const years = [fromYear, fromYear + 1, fromYear + 2, fromYear + 3];
  const perYear = years.map((y) => transitionsBetween(zone, yearStart(y), yearStart(y + 1)));
  if (!perYear.every((ts) => ts.length === 2)) return null;
  const lines: string[] = [];
  for (const kind of ['DAYLIGHT', 'STANDARD']) {
    const ofKind = perYear.map((ts) => ts.filter((t) => kindOf(t) === kind));
    if (!ofKind.every((ts) => ts.length === 1)) return null;
    const transitions = ofKind.flatMap((ts) => ts.slice(0, 1));
    const rule = yearlyRule(transitions);
    const [first] = transitions;
    if (!rule || !first) return null;
    lines.push(
      ...observance(kind, first.from, first.to, [
        `DTSTART:${formatLocal(localBefore(first))}`,
        `RRULE:FREQ=YEARLY;BYMONTH=${rule.month};BYDAY=${rule.byDay}`,
      ]),
    );
  }
  return lines;
}

/** One observance per kind of change, each listing its transitions with RDATE. */
function listedObservances(zone: string, fromYear: number, toYear: number): string[] {
  const transitions = transitionsBetween(zone, yearStart(fromYear), yearStart(toYear + 1));
  const groups = new Map<string, Transition[]>();
  for (const t of transitions) {
    const key = `${kindOf(t)} ${t.from} ${t.to}`;
    groups.set(key, [...(groups.get(key) ?? []), t]);
  }
  return [...groups.values()].flatMap((group) => {
    const [first] = group;
    if (!first) return [];
    // The first onset is listed as an RDATE too: ical.js ignores DTSTART once RDATEs are present.
    return observance(kindOf(first), first.from, first.to, [
      `DTSTART:${formatLocal(localBefore(first))}`,
      ...group.map((t) => `RDATE:${formatLocal(localBefore(t))}`),
    ]);
  });
}

/**
 * A VTIMEZONE (as iCalendar lines, without line endings) for `zone`, good for times from
 * `fromYear` to `toYear`. A zone with a yearly rule is good for any later year too, as long as
 * the rule holds. `zone` must be a valid IANA zone other than UTC.
 */
export function vtimezoneLines(zone: string, fromYear: number, toYear: number): string[] {
  // Start a year early, so the first observance is in force before the first event.
  const start = fromYear - 1;
  let body = ruleObservances(zone, start);
  if (body === null) {
    body = listedObservances(zone, start, Math.max(toYear, fromYear) + 1);
    if (body.length === 0) {
      const offset = offsetMinutes(yearStart(fromYear), zone);
      body = observance('STANDARD', offset, offset, ['DTSTART:19700101T000000']);
    }
  }
  return ['BEGIN:VTIMEZONE', `TZID:${zone}`, ...body, 'END:VTIMEZONE'];
}
