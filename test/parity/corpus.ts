import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import type { CorpusEntry } from './protocol.js';

/** Stored cases with their answers, one file per operation, that both test suites read. */
export const CORPUS_DIR = fileURLToPath(new URL('../fixtures/parity/', import.meta.url));

export function corpusOperations(): string[] {
  return readdirSync(CORPUS_DIR)
    .filter((name) => name.endsWith('.jsonl'))
    .map((name) => name.replace(/\.jsonl$/, ''));
}

export function readCorpus(op: string): CorpusEntry[] {
  return readFileSync(`${CORPUS_DIR}${op}.jsonl`, 'utf8')
    .split('\n')
    .filter((line) => line !== '')
    .map((line) => JSON.parse(line) as CorpusEntry);
}
