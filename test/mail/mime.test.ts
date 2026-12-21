import { describe, expect, it } from 'vitest';
import { analyseStructure, type MessageLayout } from '../../src/tools/mail/mime.js';

const parts = (layout: MessageLayout) =>
  layout.body.map((s) => ({ plain: s.plain.map((p) => p.part), html: s.html.map((p) => p.part) }));

describe('analyseStructure', () => {
  it('uses part 1 for a single-part message', () => {
    expect(analyseStructure({ type: 'text/plain' })).toEqual({
      body: [{ plain: [{ part: '1', type: 'text/plain', charset: null, size: null }], html: [] }],
      attachments: [],
    });
  });

  it('handles a missing structure', () => {
    expect(analyseStructure(undefined)).toEqual({ body: [], attachments: [] });
  });

  it('finds both renderings of multipart/alternative and the attachments of multipart/mixed', () => {
    const layout = analyseStructure({
      type: 'multipart/mixed',
      childNodes: [
        {
          part: '1',
          type: 'multipart/alternative',
          childNodes: [
            { part: '1.1', type: 'text/plain' },
            { part: '1.2', type: 'text/html' },
          ],
        },
        {
          part: '2',
          type: 'application/pdf',
          size: 4096,
          disposition: 'attachment',
          dispositionParameters: { filename: 'invoice.pdf' },
        },
        {
          part: '3',
          type: 'text/plain',
          disposition: 'attachment',
          dispositionParameters: { filename: 'notes.txt' },
        },
      ],
    });
    expect(parts(layout)).toEqual([{ plain: ['1.1'], html: ['1.2'] }]);
    expect(layout.attachments).toEqual([
      {
        part: '2',
        filename: 'invoice.pdf',
        mimeType: 'application/pdf',
        size: 4096,
        disposition: 'attachment',
        contentId: null,
      },
      {
        part: '3',
        filename: 'notes.txt',
        mimeType: 'text/plain',
        size: null,
        disposition: 'attachment',
        contentId: null,
      },
    ]);
  });

  it('reports inline images and forwarded messages as attachments', () => {
    const layout = analyseStructure({
      type: 'multipart/related',
      childNodes: [
        { part: '1', type: 'TEXT/HTML' },
        {
          part: '2',
          type: 'image/png',
          id: '<logo@x>',
          disposition: 'inline',
          parameters: { name: 'logo.png' },
        },
        {
          part: '3',
          type: 'message/rfc822',
          childNodes: [{ part: '3.1', type: 'text/plain' }],
        },
      ],
    });
    expect(parts(layout)).toEqual([{ plain: [], html: ['1'] }]);
    expect(layout.attachments.map((a) => [a.part, a.mimeType, a.filename, a.disposition])).toEqual([
      ['2', 'image/png', 'logo.png', 'inline'],
      ['3', 'message/rfc822', null, null],
    ]);
    expect(layout.attachments[0]?.contentId).toBe('<logo@x>');
  });

  it('keeps text after an attachment as part of the body', () => {
    const layout = analyseStructure({
      type: 'multipart/mixed',
      childNodes: [
        { part: '1', type: 'text/plain' },
        { part: '2', type: 'image/jpeg', disposition: 'inline' },
        { part: '3', type: 'text/plain' },
        { part: '4', type: 'text/html' },
      ],
    });
    expect(parts(layout)).toEqual([
      { plain: ['1'], html: [] },
      { plain: ['3'], html: [] },
      { plain: [], html: ['4'] },
    ]);
    expect(layout.attachments.map((a) => a.part)).toEqual(['2']);
  });

  it('treats an HTML rendering split around an attachment as one alternative', () => {
    const layout = analyseStructure({
      type: 'multipart/alternative',
      childNodes: [
        { part: '1', type: 'text/plain' },
        {
          part: '2',
          type: 'multipart/mixed',
          childNodes: [
            { part: '2.1', type: 'text/html' },
            { part: '2.2', type: 'application/pdf', disposition: 'inline' },
            { part: '2.3', type: 'text/html' },
            { part: '2.4', type: 'text/plain' },
          ],
        },
      ],
    });
    expect(parts(layout)).toEqual([{ plain: ['1'], html: ['2.1', '2.3', '2.4'] }]);
    expect(layout.attachments.map((a) => a.part)).toEqual(['2.2']);
  });

  it('still lists a named or attached text file as an attachment', () => {
    const layout = analyseStructure({
      type: 'multipart/mixed',
      childNodes: [
        { part: '1', type: 'text/plain' },
        { part: '2', type: 'text/plain', parameters: { name: 'log.txt' } },
        { part: '3', type: 'text/html', disposition: 'attachment' },
      ],
    });
    expect(parts(layout)).toEqual([{ plain: ['1'], html: [] }]);
    expect(layout.attachments.map((a) => a.part)).toEqual(['2', '3']);
  });
});
