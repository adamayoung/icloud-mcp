import type { CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { extractText, getDocumentProxy } from 'unpdf';
import { htmlToPlainText, tidy, truncate } from '../mail/text.js';

/**
 * Turns an attachment's bytes into MCP content a model can look at: images as image content,
 * PDFs as their extracted text, text formats as text. Shared by mail and calendar attachments.
 */

/** Largest attachment we download and convert, decoded. */
export const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024;
/** Largest image we hand back: models reject bigger ones (Claude's limit is 5 MB per image). */
export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
/** Default and largest number of characters of extracted text in one result. */
export const DEFAULT_ATTACHMENT_CHARS = 50_000;
export const MAX_ATTACHMENT_CHARS = 200_000;

/** The image formats vision models accept. */
const IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);

const TEXT_TYPES = new Set([
  'application/json',
  'application/xml',
  'application/javascript',
  'application/x-yaml',
  'application/yaml',
  'application/x-sh',
  'application/sql',
  'application/rtf',
  'image/svg+xml',
]);

const EXTENSION_TYPES: Record<string, string> = {
  pdf: 'application/pdf',
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  heic: 'image/heic',
  heif: 'image/heif',
  tif: 'image/tiff',
  tiff: 'image/tiff',
  txt: 'text/plain',
  md: 'text/markdown',
  csv: 'text/csv',
  tsv: 'text/tab-separated-values',
  html: 'text/html',
  htm: 'text/html',
  ics: 'text/calendar',
  vcf: 'text/vcard',
  json: 'application/json',
  xml: 'application/xml',
  yaml: 'application/yaml',
  yml: 'application/yaml',
  log: 'text/plain',
  svg: 'image/svg+xml',
  eml: 'message/rfc822',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  pptx: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  zip: 'application/zip',
};

/** What we know about an attachment before converting it. */
export interface AttachmentSource {
  filename: string | null;
  /** The MIME type the sender declared, lower case, without parameters. Null if none. */
  mimeType: string | null;
  /** Charset declared for a text attachment, if any. */
  charset?: string | null;
}

export class AttachmentError extends Error {
  override readonly name = 'AttachmentError';
}

/** Bytes as a size people read, e.g. "4.2 MB". */
export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

/** Refuse before downloading when the declared size is already over the limit. */
export function assertWithinLimit(
  decodedBytes: number | null,
  limit: number = MAX_ATTACHMENT_BYTES,
): void {
  if (decodedBytes !== null && decodedBytes > limit) {
    throw new AttachmentError(
      `The attachment is at least ${formatBytes(decodedBytes)}, over the ` +
        `${formatBytes(limit)} limit, so it was not downloaded.`,
    );
  }
}

/** The format sniffed from the first bytes, for senders that say `application/octet-stream`. */
function sniff(data: Buffer): string | null {
  const starts = (...bytes: number[]) => bytes.every((b, i) => data[i] === b);
  if (starts(0x25, 0x50, 0x44, 0x46, 0x2d)) return 'application/pdf'; // %PDF-
  if (starts(0x89, 0x50, 0x4e, 0x47)) return 'image/png';
  if (starts(0xff, 0xd8, 0xff)) return 'image/jpeg';
  if (starts(0x47, 0x49, 0x46, 0x38)) return 'image/gif'; // GIF8
  if (
    starts(0x52, 0x49, 0x46, 0x46) &&
    data.subarray(8, 12).toString('latin1') === 'WEBP' // RIFF....WEBP
  ) {
    return 'image/webp';
  }
  return null;
}

const GENERIC = new Set([
  'application/octet-stream',
  'application/x-download',
  'binary/octet-stream',
]);

/**
 * The type to treat the data as. The bytes win for the formats we can recognise, since senders
 * often label a PDF or photo `application/octet-stream`; then the declared type; then the
 * file extension.
 */
export function effectiveType(source: AttachmentSource, data: Buffer): string {
  const sniffed = sniff(data);
  if (sniffed !== null) return sniffed;
  const declared = source.mimeType?.toLowerCase().split(';')[0]?.trim() || null;
  if (declared !== null && !GENERIC.has(declared)) {
    // A declared PDF or image that doesn't look like one is broken; say so rather than guess.
    return declared === 'image/jpg' ? 'image/jpeg' : declared;
  }
  const extension = source.filename?.toLowerCase().match(/\.([a-z0-9]+)$/)?.[1];
  return (
    (extension !== undefined ? EXTENSION_TYPES[extension] : undefined) ?? 'application/octet-stream'
  );
}

const isTextType = (type: string) =>
  type.startsWith('text/') || TEXT_TYPES.has(type) || /\+(xml|json)$/.test(type);

/** Decode text bytes with the declared charset, falling back to UTF-8. */
function decodeText(data: Buffer, charset: string | null | undefined): string {
  try {
    return new TextDecoder(charset ?? 'utf-8').decode(data);
  } catch {
    // An unknown charset label: UTF-8 is the best guess.
    return new TextDecoder('utf-8').decode(data);
  }
}

/** Text of every page, with a marker between pages, and how many pages there are. */
async function pdfText(data: Buffer): Promise<{ pages: number; text: string }> {
  let result: { totalPages: number; text: string[] };
  try {
    // A copy: pdf.js takes ownership of (detaches) the buffer it is given.
    const pdf = await getDocumentProxy(new Uint8Array(data));
    try {
      result = await extractText(pdf, { mergePages: false });
    } finally {
      await pdf.loadingTask.destroy();
    }
  } catch (error) {
    const reason = error instanceof Error && /password/i.test(error.message);
    throw new AttachmentError(
      reason
        ? 'The PDF is password protected, so its text could not be read.'
        : 'The PDF could not be read: it looks damaged or is not really a PDF.',
    );
  }
  const text = result.text.map((page, i) => `--- Page ${i + 1} ---\n${tidy(page)}`).join('\n\n');
  return { pages: result.totalPages, text };
}

/**
 * Build the tool result for an attachment: a JSON block describing it, followed by an image block
 * or the text. `describe` is merged into the JSON (folder, uid, event id...).
 */
export async function attachmentResult(
  source: AttachmentSource,
  data: Buffer,
  describe: Record<string, unknown>,
  maxChars: number,
): Promise<CallToolResult> {
  assertWithinLimit(data.length);
  const type = effectiveType(source, data);
  const info: Record<string, unknown> = {
    ...describe,
    filename: source.filename,
    mimeType: type,
    size: data.length,
  };

  if (IMAGE_TYPES.has(type)) {
    if (data.length > MAX_IMAGE_BYTES) {
      throw new AttachmentError(
        `The image is ${formatBytes(data.length)}, over the ${formatBytes(MAX_IMAGE_BYTES)} ` +
          'that can be shown to a model.',
      );
    }
    return {
      content: [
        { type: 'text', text: JSON.stringify({ ...info, format: 'image' }, null, 2) },
        { type: 'image', data: data.toString('base64'), mimeType: type },
      ],
    };
  }

  let text: string;
  let format: string;
  if (type === 'application/pdf') {
    const pdf = await pdfText(data);
    info.pages = pdf.pages;
    format = 'pdf-text';
    text = pdf.text;
    if (text.replace(/--- Page \d+ ---/g, '').trim() === '') {
      info.note =
        'This PDF has no text layer (it is probably a scan), so there is no text to show.';
    }
  } else if (type === 'text/html' || type === 'application/xhtml+xml') {
    format = 'text';
    text = htmlToPlainText(decodeText(data, source.charset));
  } else if (isTextType(type)) {
    format = 'text';
    text = tidy(decodeText(data, source.charset));
  } else {
    throw new AttachmentError(unsupportedMessage(type, source.filename));
  }

  const cut = truncate(text, maxChars);
  info.format = format;
  info.characters = text.length;
  info.truncated = cut.truncated;
  return {
    content: [
      { type: 'text', text: JSON.stringify(info, null, 2) },
      { type: 'text', text: cut.text },
    ],
  };
}

function unsupportedMessage(type: string, filename: string | null): string {
  const name = filename === null ? 'This attachment' : `"${filename}"`;
  if (type === 'image/heic' || type === 'image/heif' || type === 'image/tiff') {
    return `${name} is a ${type} image, which can't be shown yet: only PNG, JPEG, GIF and WebP can.`;
  }
  if (type === 'message/rfc822') {
    return `${name} is an attached email, which can't be read yet.`;
  }
  return (
    `${name} is ${type}, which can't be read yet. Supported: images (PNG, JPEG, GIF, WebP), ` +
    'PDFs (as text) and text formats (plain text, HTML, CSV, JSON, XML, calendar and contact files).'
  );
}
