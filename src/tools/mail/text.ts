import { convert } from 'html-to-text';

/** Render an HTML email body as readable plain text (links kept, images and styling dropped). */
export function htmlToPlainText(html: string): string {
  const text = convert(html, {
    wordwrap: false,
    selectors: [
      { selector: 'img', format: 'skip' },
      { selector: 'a', options: { hideLinkHrefIfSameAsText: true, ignoreHref: false } },
      { selector: 'h1', options: { uppercase: false } },
      { selector: 'h2', options: { uppercase: false } },
      { selector: 'h3', options: { uppercase: false } },
      { selector: 'table', format: 'dataTable' },
    ],
  });
  return tidy(text);
}

/**
 * Drop what never shows as text from HTML source: comments, styles, scripts and the data of
 * embedded `data:` images. For mail too big to convert whole, where these are most of the size.
 */
export function stripHiddenMarkup(html: string): string {
  // Every alternative runs to its end marker or the end of the input, so this stays linear on
  // hostile input.
  return html
    .replace(/<!--[^]*?(?:-->|$)|<(style|script)\b[^]*?(?:<\/\1\s*>|$)/gi, '')
    .replace(/;base64,[a-z0-9+/=\r\n]+/gi, ';base64,');
}

/**
 * Characters that show nothing: zero-width spaces and joiners, the word joiner, soft hyphen,
 * combining grapheme joiner and BOM. Marketing mail pads its preview line with hundreds of them.
 */
const INVISIBLE_RUN = /(?:\u00ad|\u034f|\u200b|\u200c|\u200d|\u2060|\ufeff)+/g;

/**
 * Normalise line endings, drop invisible padding and collapse long runs of blank lines. A lone
 * zero-width joiner or non-joiner between visible characters stays: emoji and some scripts need it.
 */
export function tidy(text: string): string {
  return (
    text
      .replace(/\r\n?/g, '\n')
      .replace(INVISIBLE_RUN, (run, at: number, all: string) =>
        /^(?:\u200c|\u200d)$/.test(run) && isVisible(all[at - 1]) && isVisible(all[at + 1])
          ? run
          : '',
      )
      // The lookbehind keeps this linear: without it a long run of spaces takes quadratic time.
      .replace(/(?<![ \t\u00a0])[ \t\u00a0]+\n/g, '\n')
      .replace(/\n{3,}/g, '\n\n')
      .trim()
  );
}

function isVisible(char: string | undefined): boolean {
  return char !== undefined && !/\s/.test(char);
}

/** Cut `text` to at most `max` characters, without splitting a surrogate pair. */
export function truncate(text: string, max: number): { text: string; truncated: boolean } {
  if (text.length <= max) return { text, truncated: false };
  let end = max;
  const code = text.charCodeAt(end - 1);
  if (code >= 0xd800 && code <= 0xdbff) end -= 1;
  return { text: text.slice(0, end), truncated: true };
}
