/** The TypeScript side of a differential run, as a process: see `protocol.ts`. */
import { createInterface } from 'node:readline';
import { answer, operations } from './operations.js';
import type { ParityCase, ParityReply } from './protocol.js';

for await (const line of createInterface({ input: process.stdin })) {
  if (line.trim() === '') continue;
  const { id, op, input } = JSON.parse(line) as ParityCase;
  const reply: ParityReply = Object.hasOwn(operations, op)
    ? { id, output: answer(op, input) }
    : { id, unsupported: true };
  process.stdout.write(`${JSON.stringify(reply)}\n`);
}
