import type { MessageStructureObject } from 'imapflow';

export interface AttachmentInfo {
  /** IMAP body part number, e.g. "2" or "1.3". */
  part: string;
  filename: string | null;
  mimeType: string;
  /** Encoded size on the server in bytes (base64 is about 4/3 of the decoded size). */
  size: number | null;
  disposition: 'attachment' | 'inline' | null;
  contentId: string | null;
}

/** One text part to download for the body. */
export interface TextPart {
  part: string;
  type: 'text/plain' | 'text/html';
  /** Declared charset, lower case. */
  charset: string | null;
  /** Encoded size on the server in bytes. */
  size: number | null;
}

/**
 * A stretch of the body, in up to two renderings of the same text: `plain` holds only text/plain
 * parts, `html` has at least one text/html part. Either can be empty, never both. A rendering has
 * several parts when attachments split it (Apple Mail does this around inline files).
 */
export interface BodySection {
  plain: TextPart[];
  html: TextPart[];
}

export interface MessageLayout {
  /** The readable body, in reading order. Each section follows the one before it. */
  body: BodySection[];
  attachments: AttachmentInfo[];
}

/** The part number to fetch for a node. A single-part message's root has none; imapflow uses "1". */
function partNumber(node: MessageStructureObject): string {
  return node.part ?? '1';
}

function filenameOf(node: MessageStructureObject): string | null {
  return node.dispositionParameters?.filename ?? node.parameters?.name ?? null;
}

function dispositionOf(node: MessageStructureObject): AttachmentInfo['disposition'] {
  const d = node.disposition?.toLowerCase();
  return d === 'attachment' || d === 'inline' ? d : null;
}

/**
 * Walk a BODYSTRUCTURE tree and work out which parts are the readable body and which are
 * attachments. Every unnamed `text/plain` or `text/html` leaf without an `attachment` disposition
 * is body text, including text that follows an attachment. In a multipart/alternative those leaves
 * are renderings of the same text, so they make one section; anywhere else each is a section of
 * its own. All other leaves are attachments. Embedded messages (`message/rfc822`) are reported as
 * one attachment and not descended into.
 */
export function analyseStructure(root: MessageStructureObject | undefined): MessageLayout {
  const attachments: AttachmentInfo[] = [];
  if (root === undefined) return { body: [], attachments };

  const visit = (node: MessageStructureObject): BodySection[] => {
    const type = node.type.toLowerCase();
    if (type.startsWith('multipart/')) {
      const children = (node.childNodes ?? []).map(visit);
      return type === 'multipart/alternative' ? mergeAlternatives(children) : children.flat();
    }

    const disposition = dispositionOf(node);
    const filename = filenameOf(node);
    if (
      (type === 'text/plain' || type === 'text/html') &&
      disposition !== 'attachment' &&
      filename === null
    ) {
      const text: TextPart = {
        part: partNumber(node),
        type,
        charset: node.parameters?.charset?.toLowerCase() ?? null,
        size: node.size ?? null,
      };
      return [type === 'text/plain' ? { plain: [text], html: [] } : { plain: [], html: [text] }];
    }

    attachments.push({
      part: partNumber(node),
      filename,
      mimeType: type,
      size: node.size ?? null,
      disposition,
      contentId: node.id ?? null,
    });
    return [];
  };

  return { body: visit(root), attachments };
}

/** The children of a multipart/alternative as one section: the first plain and first HTML one. */
function mergeAlternatives(children: BodySection[][]): BodySection[] {
  const withText = children.filter((sections) => sections.length > 0);
  const plain = withText.find((sections) => sections.every((s) => s.plain.length > 0));
  const html = withText.find((sections) => sections.some((s) => s.html.length > 0));
  if (plain === undefined && html === undefined) return [];
  return [
    {
      plain: (plain ?? []).flatMap((s) => s.plain),
      html: (html ?? []).flatMap((s) => (s.html.length > 0 ? s.html : s.plain)),
    },
  ];
}
