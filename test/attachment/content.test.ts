import { describe, expect, it } from 'vitest';
import {
  AttachmentError,
  attachmentResult,
  effectiveType,
  MAX_ATTACHMENT_BYTES,
  MAX_IMAGE_BYTES,
} from '../../src/tools/attachment/content.js';
import { JPEG, makePdf, PNG } from './samples.js';

type Block = { type: string; text?: string; data?: string; mimeType?: string };
const blocks = (result: { content: unknown[] }) => result.content as Block[];
const infoOf = (result: { content: unknown[] }) =>
  JSON.parse(blocks(result)[0]?.text ?? '{}') as Record<string, unknown>;

describe('effectiveType', () => {
  it('trusts recognisable bytes over a generic or wrong label', () => {
    expect(effectiveType({ filename: 'x.bin', mimeType: 'application/octet-stream' }, PNG)).toBe(
      'image/png',
    );
    expect(effectiveType({ filename: null, mimeType: 'text/plain' }, makePdf('Hi'))).toBe(
      'application/pdf',
    );
  });

  it('falls back to the declared type, then the extension', () => {
    const text = Buffer.from('a,b\n1,2');
    expect(effectiveType({ filename: 'x', mimeType: 'text/csv' }, text)).toBe('text/csv');
    expect(effectiveType({ filename: 'x', mimeType: 'image/jpg' }, text)).toBe('image/jpeg');
    expect(
      effectiveType({ filename: 'data.CSV', mimeType: 'application/octet-stream' }, text),
    ).toBe('text/csv');
    expect(effectiveType({ filename: null, mimeType: null }, text)).toBe(
      'application/octet-stream',
    );
  });
});

describe('attachmentResult', () => {
  it('returns images as image content, base64, after a JSON description', async () => {
    const result = await attachmentResult(
      { filename: 'dot.png', mimeType: 'image/png' },
      PNG,
      { uid: 3 },
      1000,
    );
    expect(infoOf(result)).toEqual({
      uid: 3,
      filename: 'dot.png',
      mimeType: 'image/png',
      size: PNG.length,
      format: 'image',
    });
    expect(blocks(result)[1]).toEqual({
      type: 'image',
      data: PNG.toString('base64'),
      mimeType: 'image/png',
    });
    expect(result).not.toHaveProperty('structuredContent');
  });

  it('extracts the text of a PDF, page by page', async () => {
    const result = await attachmentResult(
      { filename: 'invoice.pdf', mimeType: 'application/octet-stream' },
      makePdf('Invoice 42 total 99 GBP'),
      {},
      1000,
    );
    expect(infoOf(result)).toMatchObject({
      mimeType: 'application/pdf',
      format: 'pdf-text',
      pages: 1,
      truncated: false,
    });
    expect(blocks(result)[1]?.text).toBe('--- Page 1 ---\nInvoice 42 total 99 GBP');
  });

  it('notes a PDF without text', async () => {
    const result = await attachmentResult(
      { filename: 'scan.pdf', mimeType: 'application/pdf' },
      makePdf(''),
      {},
      1000,
    );
    expect(infoOf(result).note).toMatch(/no text layer/);
  });

  it('says a broken PDF could not be read', async () => {
    await expect(
      attachmentResult(
        { filename: 'x.pdf', mimeType: 'application/pdf' },
        Buffer.from('not a pdf'),
        {},
        1000,
      ),
    ).rejects.toThrow(/could not be read/);
  });

  it('decodes text in its charset and converts HTML to text', async () => {
    const latin1 = await attachmentResult(
      { filename: 'notes.txt', mimeType: 'text/plain', charset: 'iso-8859-1' },
      Buffer.from('Café menu', 'latin1'),
      {},
      1000,
    );
    expect(blocks(latin1)[1]?.text).toBe('Café menu');

    const html = await attachmentResult(
      { filename: 'page.html', mimeType: 'text/html', charset: 'no-such-charset' },
      Buffer.from('<h1>Agenda</h1><p>Item <b>one</b></p>'),
      {},
      1000,
    );
    expect(blocks(html)[1]?.text).toBe('Agenda\n\nItem one');
  });

  it('truncates long text and says so', async () => {
    const result = await attachmentResult(
      { filename: 'big.txt', mimeType: 'text/plain' },
      Buffer.from('x'.repeat(500)),
      {},
      100,
    );
    expect(infoOf(result)).toMatchObject({ characters: 500, truncated: true });
    expect(blocks(result)[1]?.text).toHaveLength(100);
  });

  it('refuses types it cannot show, with the reason', async () => {
    await expect(
      attachmentResult({ filename: 'IMG_1.HEIC', mimeType: 'image/heic' }, JPEG.subarray(3), {}, 1),
    ).rejects.toThrow(/"IMG_1.HEIC" is a image\/heic image/);
    await expect(
      attachmentResult(
        { filename: 'a.zip', mimeType: 'application/zip' },
        Buffer.from('PK'),
        {},
        1,
      ),
    ).rejects.toThrow(AttachmentError);
  });

  it('refuses images too big to show and anything over the limit', async () => {
    const bigImage = Buffer.concat([JPEG, Buffer.alloc(MAX_IMAGE_BYTES)]);
    await expect(
      attachmentResult({ filename: 'a.jpg', mimeType: 'image/jpeg' }, bigImage, {}, 1),
    ).rejects.toThrow(/over the 5.0 MB that can be shown/);
    await expect(
      attachmentResult(
        { filename: 'a.txt', mimeType: 'text/plain' },
        Buffer.alloc(MAX_ATTACHMENT_BYTES + 1),
        {},
        1,
      ),
    ).rejects.toThrow(/over the 10.0 MB limit/);
  });
});
