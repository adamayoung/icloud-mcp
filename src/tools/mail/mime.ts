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

export interface BodyParts {
  plain?: string;
  html?: string;
}

export interface MessageLayout {
  body: BodyParts;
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
 * attachments. The first non-attachment `text/plain` and `text/html` leaves are the body (in a
 * multipart/alternative they are the two renderings of the same text); every other leaf with a
 * filename, an `attachment` disposition or a non-text type is reported as an attachment. Embedded
 * messages (`message/rfc822`) are reported as one attachment and not descended into.
 */
export function analyseStructure(root: MessageStructureObject | undefined): MessageLayout {
  const layout: MessageLayout = { body: {}, attachments: [] };
  if (root === undefined) return layout;

  const visit = (node: MessageStructureObject): void => {
    const type = node.type.toLowerCase();
    if (type.startsWith('multipart/')) {
      for (const child of node.childNodes ?? []) visit(child);
      return;
    }

    const disposition = dispositionOf(node);
    const filename = filenameOf(node);
    const isBodyText =
      (type === 'text/plain' || type === 'text/html') &&
      disposition !== 'attachment' &&
      filename === null;

    if (isBodyText) {
      const key = type === 'text/plain' ? 'plain' : 'html';
      if (layout.body[key] === undefined) {
        layout.body[key] = partNumber(node);
        return;
      }
    }

    layout.attachments.push({
      part: partNumber(node),
      filename,
      mimeType: type,
      size: node.size ?? null,
      disposition,
      contentId: node.id ?? null,
    });
  };

  visit(root);
  return layout;
}
