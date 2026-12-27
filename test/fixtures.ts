import { readFileSync } from 'node:fs';

const FIXTURES = new URL('./fixtures/', import.meta.url);

/**
 * A file from `test/fixtures`, which the Swift tests read too. Text is byte for byte what iCloud
 * would send, CRLF line endings included.
 */
export const fixture = (path: string): string => readFileSync(new URL(path, FIXTURES), 'utf8');
