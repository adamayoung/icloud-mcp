import { editCase } from './calendarEdit.js';
import { contactsReadCase, contactsWriteCase } from './contacts.js';
import { expandCase, ruleCase, seriesCase } from './generateRecurrence.js';
import { mailHtmlCase, mailTidyCase } from './mailText.js';
import type { ParityCase } from './protocol.js';
import { Random } from './random.js';

const generators: Readonly<Record<string, (random: Random, id: string) => ParityCase>> = {
  'recur.rule': ruleCase,
  'recur.series': seriesCase,
  'calendar.expand': expandCase,
  'calendar.edit': editCase,
  'contacts.read': contactsReadCase,
  'contacts.write': contactsWriteCase,
  'mail.html': mailHtmlCase,
  'mail.tidy': mailTidyCase,
};

export const generatedOperations = Object.keys(generators);

/** Case `index` of a seeded run. Each has its own generator, so one can be made on its own. */
export function generateCase(op: string, seed: number, index: number): ParityCase {
  const generator = generators[op];
  if (generator === undefined) {
    throw new Error(`No generator for ${op}. Known: ${generatedOperations.join(', ')}`);
  }
  // Spread seed and index apart so neighbouring runs share no cases.
  const random = new Random(Math.imul(seed, 0x9e3779b1) ^ Math.imul(index + 1, 0x85ebca6b));
  return generator(random, `${op}/${seed}/${index}`);
}
