import { describe, expect, it } from 'vitest';
import { htmlToPlainText, stripHiddenMarkup, tidy, truncate } from '../../src/tools/mail/text.js';

describe('htmlToPlainText', () => {
  it('keeps text and links, drops images, styles and scripts', () => {
    const text = htmlToPlainText(
      '<html><head><style>p{color:red}</style><script>x()</script></head><body>' +
        '<h1>Hello</h1><p>See <a href="https://example.com/a">the docs</a>.</p>' +
        '<img src="cid:logo"><p>Bye</p></body></html>',
    );
    expect(text).toContain('Hello');
    expect(text).toContain('the docs [https://example.com/a]');
    expect(text).toContain('Bye');
    expect(text).not.toMatch(/color|x\(\)|cid:/);
  });

  it('does not repeat a link whose text is the URL', () => {
    expect(htmlToPlainText('<a href="https://a.example/">https://a.example/</a>')).toBe(
      'https://a.example/',
    );
  });
});

describe('tidy', () => {
  it('normalises newlines and collapses blank runs', () => {
    expect(tidy('a  \r\n\r\n\r\n\r\nb\r  c\n')).toBe('a\n\nb\n  c');
  });

  it('drops invisible padding but keeps joiners inside emoji', () => {
    // Zero-width characters mixed with plain, no-break and figure spaces.
    const padding = '\ufeff\u034f \u00a0\u2007'.repeat(50);
    expect(tidy(`Thanks for your order. ${padding}\n\n\u200d\n\u200d\nHey\u00ad there\u200b`)).toBe(
      'Thanks for your order.\n\nHey there',
    );
    expect(tidy('family \u{1f468}\u200d\u{1f469}\u200d\u{1f467} here')).toBe(
      'family \u{1f468}\u200d\u{1f469}\u200d\u{1f467} here',
    );
  });

  it('copes with a huge run of spaces', () => {
    expect(tidy(`a${' '.repeat(1_000_000)}b`)).toHaveLength(1_000_002);
  });
});

describe('truncate', () => {
  it('leaves short text alone', () => {
    expect(truncate('abc', 5)).toEqual({ text: 'abc', truncated: false });
  });

  it('cuts long text', () => {
    expect(truncate('abcdef', 4)).toEqual({ text: 'abcd', truncated: true });
  });

  it('does not split a surrogate pair', () => {
    expect(truncate('ab😀c', 3)).toEqual({ text: 'ab', truncated: true });
  });
});

describe('stripHiddenMarkup', () => {
  it('drops comments, styles, scripts and embedded data, and keeps the rest', () => {
    expect(
      stripHiddenMarkup(
        '<!-- a <style> --><STYLE type="x">p{}</Style ><p>Hi</p><script>s()</script>' +
          '<img src="data:image/png;base64,AAAA\r\nBB=="><b>there</b>',
      ),
    ).toBe('<p>Hi</p><img src="data:image/png;base64,"><b>there</b>');
  });

  it('drops an unclosed block to the end', () => {
    expect(stripHiddenMarkup('<p>Hi</p><style>p{}')).toBe('<p>Hi</p>');
  });
});
