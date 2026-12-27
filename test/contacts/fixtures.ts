import { fixture } from '../fixtures.js';

/** An iPhone-style vCard 3.0 with Apple's grouped labels. */
export const jane = fixture('vcard/jane.vcf');

/** A company card with no person name. */
export const acme = fixture('vcard/acme.vcf');

export const bob = fixture('vcard/bob.vcf');

/** iCloud stores contact groups as vCards too. */
export const group = fixture('vcard/group.vcf');
