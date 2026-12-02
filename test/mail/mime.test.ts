import { describe, expect, it } from 'vitest';
import { analyseStructure } from '../../src/tools/mail/mime.js';

describe('analyseStructure', () => {
  it('uses part 1 for a single-part message', () => {
    expect(analyseStructure({ type: 'text/plain' })).toEqual({
      body: { plain: '1' },
      attachments: [],
    });
  });

  it('handles a missing structure', () => {
    expect(analyseStructure(undefined)).toEqual({ body: {}, attachments: [] });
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
    expect(layout.body).toEqual({ plain: '1.1', html: '1.2' });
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
    expect(layout.body).toEqual({ html: '1' });
    expect(layout.attachments.map((a) => [a.part, a.mimeType, a.filename, a.disposition])).toEqual([
      ['2', 'image/png', 'logo.png', 'inline'],
      ['3', 'message/rfc822', null, null],
    ]);
    expect(layout.attachments[0]?.contentId).toBe('<logo@x>');
  });

  it('treats a second plain-text part as an attachment', () => {
    const layout = analyseStructure({
      type: 'multipart/mixed',
      childNodes: [
        { part: '1', type: 'text/plain' },
        { part: '2', type: 'text/plain' },
      ],
    });
    expect(layout.body).toEqual({ plain: '1' });
    expect(layout.attachments.map((a) => a.part)).toEqual(['2']);
  });
});
