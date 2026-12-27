import { z } from 'zod';
import { htmlToPlainText, stripHiddenMarkup, tidy } from '../../src/tools/mail/text.js';
import type { ParityCase } from './protocol.js';
import type { Random } from './random.js';

const HtmlInput = z.object({ html: z.string() });
const TextInput = z.object({ text: z.string() });

/** `mail.html`: an HTML body as the plain text a model reads, and with its hidden parts cut. */
export function mailHtml(raw: unknown): unknown {
  const { html } = HtmlInput.parse(raw);
  return { text: htmlToPlainText(html), stripped: stripHiddenMarkup(html) };
}

/** `mail.tidy`: the clean-up every body gets, plain text ones included. */
export function mailTidy(raw: unknown): unknown {
  return { text: tidy(TextInput.parse(raw).text) };
}

const WORDS = [
  ...[
    'Hello',
    'your order',
    'Tom &amp; Jerry',
    '&pound;12.50',
    '&nbsp;',
    'caf&eacute;',
    '&#8217;s',
  ],
  ...[
    'a  b',
    '1 &lt; 2',
    '&copy; 2026',
    '日本語',
    '👩‍👩‍👧',
    '&zwnj;&nbsp;&zwnj;',
    'line\n  break',
    '&unknown;',
  ],
];

const TAGS: readonly ((inner: () => string, random: Random) => string)[] = [
  (i) => `<p>${i()}</p>`,
  (i) => `<p style="color:red">${i()}</p>`,
  (i) => `<div>${i()}</div>`,
  (i) => `<div><div>${i()}</div>${i()}</div>`,
  (i) => `<b>${i()}</b> `,
  (i) => `<span>${i()}</span>`,
  (i) => `${i()}<br>${i()}`,
  (i, r) => `<h${r.int(1, 6)}>${i()}</h${r.int(1, 6)}>`,
  (i) => `<h2>${i()}</h2>`,
  (i) => `<a href="https://example.com/a?b=1&amp;c=2">${i()}</a>`,
  () => '<a href="https://example.com/">https://example.com/</a>',
  (i) => `<a href="mailto:jo@example.com">${i()}</a>`,
  (i) => `<a>${i()}</a>`,
  (i) => `<a href="#top">${i()}</a>`,
  (i) => `<ul><li>${i()}</li><li>${i()}</li></ul>`,
  (i, r) =>
    `<ol start="${r.int(1, 12)}"><li>${i()}</li><li>${i()}<ul><li>${i()}</li></ul></li></ol>`,
  (i) => `<blockquote>${i()}</blockquote>`,
  (i) =>
    `<table><tr><th>${i()}</th><th>${i()}</th></tr><tr><td>${i()}</td><td>${i()}</td></tr></table>`,
  (i) =>
    `<table><tr><td colspan="2">${i()}</td></tr><tr><td>${i()}</td><td>${i()}</td></tr></table>`,
  (i) => `<table><tbody><tr><td><table><tr><td>${i()}</td></tr></table></td></tr></tbody></table>`,
  (i) => `<pre>${i()}\n  kept</pre>`,
  () => '<img src="cid:logo" alt="Logo">',
  () => '<img src="data:image/png;base64,AAAA\r\nBB==">',
  () => '<hr>',
  () => '<!-- <p>hidden</p> -->',
  () => '<style>p{color:red}</style>',
  () => '<script>if (a < b) alert("x")</script>',
  (i) => `<center><font size="2">${i()}</font></center>`,
  // Broken markup, as mail has it.
  (i) => `<p>${i()}<p>${i()}`,
  (i) => `<b><i>${i()}</b></i>`,
  (i) => `${i()}</div>`,
  (i) => `<td>${i()}</td>`,
];

export function mailHtmlCase(random: Random, id: string): ParityCase {
  const inner = (depth: number): string => {
    if (depth <= 0 || random.chance(0.35)) return random.pick(WORDS);
    return random.pick(TAGS)(() => inner(depth - 1), random);
  };
  const body = Array.from({ length: random.int(1, 5) }, () => inner(3)).join(
    random.pick(['', '\n', '\r\n  ']),
  );
  const html = random.chance(0.4)
    ? `<!DOCTYPE html><html><head><title>Subject</title></head><body>${body}</body></html>`
    : body;
  return { id, op: 'mail.html', input: { html } };
}

const PIECES = [
  ...['a', 'word', ' ', '  ', '\t', '\n', '\n\n\n', '\r\n', '\r', '\u00a0', '\u2007', '\u3000'],
  ...['\u00ad', '\u034f', '\u200b', '\u200c', '\u200d', '\u2060', '\ufeff', '\u2028', '\u0085'],
  ...['👩\u200d👧', 'é', 'e\u0301', '\u000b', '\u000c'],
];

export function mailTidyCase(random: Random, id: string): ParityCase {
  const text = Array.from({ length: random.int(1, 30) }, () => random.pick(PIECES)).join('');
  return { id, op: 'mail.tidy', input: { text } };
}
