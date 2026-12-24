/**
 * Text as search compares it: lower case with accents removed, so "jose" finds "José" and
 * "cafe" finds "Café".
 */
export function foldText(text: string): string {
  return text.normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase();
}
