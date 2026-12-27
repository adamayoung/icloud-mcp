// Writes documents.jsonl: what ical.js, as the TypeScript server uses it, makes of many iCalendar and
// vCard documents. ContentLineKitTests holds the Swift parser and serialiser to it.
//
//   npx tsx swift/Tests/Fixtures/ContentLineKit/generate.mjs
//
// Half the documents are the repo's own fixtures with random damage, half are made of random
// properties. The seed is fixed, so running it again changes nothing.
import { writeFileSync } from 'node:fs';
import ICAL from 'ical.js';
import * as calendars from '../../../../test/calendar/fixtures.ts';
import * as contacts from '../../../../test/contacts/fixtures.ts';

const COUNT = 300;
const { icalendar, vcard, vcard3 } = ICAL.design;

let seed = 1;
function random() {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
}
const upTo = (n) => Math.floor(random() * n);
const pick = (list) => list[upTo(list.length)];
const chance = (p) => random() < p;

const documents = [...Object.values(calendars), ...Object.values(contacts)].filter(
  (v) => typeof v === 'string' && v.startsWith('BEGIN:'),
);

const names = [
  ...new Set([icalendar, vcard, vcard3].flatMap((set) => Object.keys(set.property))),
  ...['x-foo', 'x-apple-structured-location', 'item1.email', 'item2.x-ablabel', 'a.b.c'],
];
const types = [icalendar, vcard, vcard3].flatMap((set) => Object.keys(set.value)).concat('x-y', '');
const parameters =
  'tzid member delegated-to delegated-from sent-by type cn partstat x-p encoding group altrep range'.split(
    ' ',
  );
const parameterValues = [
  ...['a', '"a"', 'HOME,VOICE', '"a,b"', '"a:b;c,d"', '', '"x', 'a"b', 'a=b', 'é😀', 'pref'],
  ...['"mailto:a@x"', '"mailto:a@x","mailto:b@x"', '"a","b","c;d"', 'Europe/London'],
  ...['a^nb', '"a^\'b^^"', 'a\\,b', '"a\\nb":c'],
];
const values = [
  ...['20261203T090000Z', '20261203T090000', '20261203', '2026-12-03', '1980-02-29', '--0229'],
  ...['--1203T10', '19960415T231000-0600', '2026-01-01T00:00:00Z', 'T102200', '0900Z', '090000'],
  ...['PT15M', '-P1DT2H', '20261203T090000Z/PT1H', '20261203T090000Z/20261203T100000Z'],
  ...['20261203T090000,20261204T090000', '20261203/20261204/x', '+0100', '-053015', '+01:00'],
  ...['37.50;-122.0', '1e-7;1e25', '007', '-0', '12abc', '0.1', '99999999999999999999999', 'TRUE'],
  ...['Doe;Jane;Q,R;Dr;', ';;1 High St;London\\, UK;;N1 1AA;', 'a,b,c', 'a;b;c', '\\\\;x;\\\\,y'],
  ...['a\\,b\\;c\\nd\\\\e\\Nf\\x\\', '', ' ', 'é中 text', 'https://x.example/a?b=c;d=e:f', '"q"'],
  ...['+44 (0)7700 900123,1;2', '😀'.repeat(30), 'x'.repeat(200), 'e\u0301:'.repeat(40), 'a\rb'],
  ...['FREQ=WEEKLY;BYDAY=MO', 'FREQ=WEEKLY;BYDAY=MO;', 'FREQ=daily', 'FREQ=DAILY;BYHOUR=24'],
  ...['FREQ=MONTHLY;BYDAY=-1FR,+2MO,2MO,-1FR;UNTIL=20271231T000000Z', 'FREQ=DAILY;BYDAY=54MO'],
  ...['freq=DAILY;count=05;INTERVAL=0', 'FREQ=DAILY;UNTIL=20271231;WKST=SU;X-A=1;=;'],
  ...['FREQ=YEARLY;BYMONTHDAY=+3,3,3x,-1;BYSETPOS=-1', 'FREQ=DAILY;COUNT', 'COUNT=3'],
  ...['FREQ=DAILY;UNTIL=20271231T09', 'FREQ=DAILY;BYMONTH=1,,2', 'FREQ=DAILY;COUNT=3;COUNT=4'],
];
const lineEnd = () => (chance(0.2) ? '\n' : '\r\n');
const anyCase = (s) => (chance(0.6) ? s.toUpperCase() : s);

function property() {
  let line = anyCase(pick(names));
  for (let i = upTo(4) - 1; i > 0; i--) {
    line += chance(0.3)
      ? `;${anyCase('value')}=${anyCase(pick(types))}`
      : `;${anyCase(pick(parameters))}${chance(0.03) ? '' : '='}${pick(parameterValues)}`;
  }
  line += (chance(0.02) ? '' : ':') + pick(values);
  if (chance(0.2)) {
    const at = 1 + upTo(line.length - 1);
    line = `${line.slice(0, at)}${lineEnd()}${pick([' ', '\t'])}${line.slice(at)}`;
  }
  return line + lineEnd();
}

function component(name, depth) {
  let text = `BEGIN:${name}${lineEnd()}`;
  if (name === 'VCARD') text += `VERSION:${pick(['3.0', '3.0', '4.0', '2.1'])}${lineEnd()}`;
  for (let i = upTo(5); i > 0; i--) text += property();
  if (depth < 3 && chance(0.5)) text += component(pick(['VEVENT', 'VALARM', 'X-C']), depth + 1);
  if (chance(0.3)) text += property();
  return chance(0.01) ? text : `${text}END:${name}${lineEnd()}`;
}

function damaged(text) {
  for (let i = 1 + upTo(3); i > 0; i--) {
    const at = upTo(text.length);
    const extra = pick([
      ...[';', ':', ',', '"', '=', '\\', '\n', '\r\n ', ' ', '^', 'Z', 'T', '\u0301', '.'],
    ]);
    text = chance(0.4)
      ? text.slice(0, at) + text.slice(at + 1 + upTo(3))
      : text.slice(0, at) + extra + text.slice(at);
  }
  return text;
}

/** ical.js's tree with what Swift holds as text written as text, and parameters in order. */
function plain([name, properties, components], isCalendar) {
  const value = (v, type) => {
    if (type === 'recur' && !Array.isArray(v) && typeof v === 'object') {
      return icalendar.value.recur.toICAL(v);
    }
    if (type === 'period' && isCalendar && Array.isArray(v)) return v.join('/');
    return v;
  };
  return {
    name,
    properties: properties.map(([property, params, type, ...all]) => ({
      name: property,
      parameters: Object.entries(params).map(([key, v]) => [key, v]),
      type,
      values: all.map((v) => value(v, type)),
    })),
    components: components.map((c) => plain(c, isCalendar)),
  };
}

function expected(input) {
  let parsed;
  try {
    parsed = ICAL.parse(input);
  } catch {
    return { input, error: true };
  }
  const roots = Array.isArray(parsed[0]) ? parsed : [parsed];
  if (roots.length !== 1 || parsed.length === 0) return undefined;
  try {
    return { input, tree: plain(parsed, parsed[0] !== 'vcard'), text: ICAL.stringify(parsed) };
  } catch {
    return undefined;
  }
}

/** Input Swift and JavaScript can't agree on: half characters, and objects with number keys. */
const isComparable = (row) =>
  !/\\ud[89a-f]/.test(JSON.stringify(row)) && !/(^|[:;])\d+[^;]*=undefined/.test(row.text ?? '');

const rows = documents.map(expected);
while (rows.length < COUNT) {
  const input = chance(0.5)
    ? damaged(pick(documents))
    : component(pick(['VCALENDAR', 'VEVENT', 'VCARD', 'VCARD']), 0);
  const row = expected(input.toWellFormed());
  if (row !== undefined && isComparable(row)) rows.push(row);
}
writeFileSync(
  new URL('documents.jsonl', import.meta.url),
  rows.map((row) => `${JSON.stringify(row)}\n`).join(''),
);
