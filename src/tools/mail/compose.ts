import { randomBytes } from 'node:crypto';

/** A draft to save. Everything the user sees in the preview; Date and Message-ID come at save. */
export interface DraftSpec {
  from: string;
  to: string[];
  cc: string[];
  bcc: string[];
  subject: string;
  body: string;
  inReplyTo: string | null;
  references: string[];
}

/**
 * Build an RFC 5322 message for a draft: plain text, UTF-8, base64 body. It's only ever APPENDed
 * to Drafts; nothing here (or anywhere in this server) can send it.
 */
export function buildDraft(spec: DraftSpec, now: Date = new Date()): string {
  const domain = spec.from.split('@')[1] ?? 'localhost';
  const headers: [string, string][] = [
    ['From', spec.from],
    ['Date', now.toUTCString().replace('GMT', '+0000')],
    ['Message-ID', `<${randomBytes(12).toString('hex')}.draft@${domain}>`],
    ['Subject', encodeWord(spec.subject)],
  ];
  if (spec.to.length > 0) headers.push(['To', spec.to.join(', ')]);
  if (spec.cc.length > 0) headers.push(['Cc', spec.cc.join(', ')]);
  if (spec.bcc.length > 0) headers.push(['Bcc', spec.bcc.join(', ')]);
  if (spec.inReplyTo !== null) headers.push(['In-Reply-To', spec.inReplyTo]);
  if (spec.references.length > 0) headers.push(['References', spec.references.join(' ')]);
  headers.push(
    ['MIME-Version', '1.0'],
    ['Content-Type', 'text/plain; charset=utf-8'],
    ['Content-Transfer-Encoding', 'base64'],
    // Lets Apple Mail open it as an editable draft.
    ['X-Uniform-Type-Identifier', 'com.apple.mail-draft'],
  );

  for (const [name, value] of headers) {
    if (/[\r\n]/.test(value)) throw new Error(`Header ${name} contains a line break`);
  }
  const body = Buffer.from(spec.body.replace(/\r?\n/g, '\r\n'), 'utf8').toString('base64');
  const lines = body.match(/.{1,76}/g) ?? [];
  return `${headers.map(([n, v]) => `${n}: ${v}`).join('\r\n')}\r\n\r\n${lines.join('\r\n')}\r\n`;
}

/** RFC 2047 encode a header value if it isn't plain printable ASCII. */
export function encodeWord(value: string): string {
  if (/^[\x20-\x7e]*$/.test(value)) return value;
  // Encode in chunks of whole characters so no encoded word splits a UTF-8 sequence.
  const words: string[] = [];
  let chunk = '';
  for (const char of value) {
    if (Buffer.byteLength(chunk + char, 'utf8') > 45) {
      words.push(chunk);
      chunk = '';
    }
    chunk += char;
  }
  if (chunk !== '') words.push(chunk);
  return words.map((w) => `=?UTF-8?B?${Buffer.from(w, 'utf8').toString('base64')}?=`).join(' ');
}

export function replySubject(subject: string | null): string {
  const base = (subject ?? '').trim();
  return /^re:/i.test(base) ? base : `Re: ${base}`.trim();
}

/** Message ids from a References header plus the parent's id, newest last, at most 20. */
export function replyReferences(references: string | null, parentId: string | null): string[] {
  const ids: string[] = [...((references ?? '').match(/<[^<>\s]+>/g) ?? [])];
  if (parentId !== null && !ids.includes(parentId)) ids.push(parentId);
  return ids.slice(-20);
}

/** The reply body: the user's text, then the original quoted with "> ". */
export function quoteReply(
  text: string,
  original: { date: string | null; from: string | null; body: string },
): string {
  const who = original.from ?? 'someone';
  const when = original.date === null ? '' : `On ${readableDate(original.date)}, `;
  const quoted = original.body
    .split('\n')
    .map((line) => (line === '' ? '>' : `> ${line}`))
    .join('\n');
  return `${text.replace(/\s+$/, '')}\n\n${when}${who} wrote:\n\n${quoted}\n`;
}

const QUOTE_DATE = new Intl.DateTimeFormat('en-GB', {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
  hour: '2-digit',
  minute: '2-digit',
  hour12: false,
  timeZone: 'UTC',
});

/** An ISO date as a person would write it in a reply, e.g. "14 Dec 2026 at 16:30 UTC". */
function readableDate(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso;
  const part = (type: Intl.DateTimeFormatPartTypes) =>
    QUOTE_DATE.formatToParts(date).find((p) => p.type === type)?.value ?? '';
  return `${part('day')} ${part('month')} ${part('year')} at ${part('hour')}:${part('minute')} UTC`;
}
