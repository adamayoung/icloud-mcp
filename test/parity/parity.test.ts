import { afterEach, describe, expect, it } from 'vitest';
import { compare } from './compare.js';
import { corpusOperations, readCorpus } from './corpus.js';
import { generateCase, generatedOperations } from './generate.js';
import { answer, operations } from './operations.js';
import { Peer } from './peer.js';
import type { ParityCase } from './protocol.js';

describe('stored corpus', () => {
  it('has a file for every operation', () => {
    expect(corpusOperations().sort()).toEqual(Object.keys(operations).sort());
  });

  // A failure here means the TypeScript behaviour changed (or ical.js did): the Swift suite reads
  // the same file. If the change is meant, run `npm run parity -- --write-corpus`.
  it.each(corpusOperations())('%s still gives the stored answers', (op) => {
    const changed = readCorpus(op).filter((entry) => {
      expect(entry.op).toBe(op);
      return JSON.stringify(answer(op, entry.input)) !== JSON.stringify(entry.expected);
    });
    expect(changed.map((entry) => entry.id)).toEqual([]);
  });
});

describe('generated cases', () => {
  it.each(generatedOperations)('%s makes the same case from the same seed', (op) => {
    const ids = [0, 1, 2, 3, 4];
    const make = (seed: number) => ids.map((i) => generateCase(op, seed, i).input);
    expect(make(1)).toEqual(make(1));
    expect(make(1)).not.toEqual(make(2));
  });
});

describe('compare', () => {
  const peers: Peer[] = [];
  /** A peer that answers each case with the value of a JavaScript expression over `input`. */
  const peer = (expression: string, timeoutMs = 300) => {
    const script = `
      require('node:readline').createInterface({ input: process.stdin }).on('line', (line) => {
        const { id, op, input } = JSON.parse(line);
        const reply = op === 'test' ? { id, output: ${expression} } : { id, unsupported: true };
        console.log(JSON.stringify(reply));
      });`;
    const made = new Peer([process.execPath, '-e', script], timeoutMs);
    peers.push(made);
    return made;
  };
  afterEach(() => peers.splice(0).forEach((p) => p.stop()));

  const cases = [1, 2, 3].map((n): ParityCase => ({ id: `test/${n}`, op: 'test', input: { n } }));
  const idsOf = (list: { case: ParityCase }[]) => list.map((d) => d.case.id);

  it('counts equal answers and reports different ones, ignoring key order', async () => {
    const summary = await compare(
      cases,
      peer('{ a: input.n, b: 0 }'),
      peer('{ b: 0, a: input.n === 2 ? 99 : input.n }'),
    );
    expect(summary).toMatchObject({ compared: 3, same: 2, oracleTimeouts: [] });
    expect(idsOf(summary.different)).toEqual(['test/2']);
  });

  it('carries on after the candidate crashes or hangs', async () => {
    const summary = await compare(
      cases,
      peer('input.n'),
      peer('input.n === 1 ? process.exit(3) : input.n === 2 ? (() => { for (;;); })() : 3'),
    );
    expect(summary.different.map((d) => d.candidate.kind)).toEqual(['crash', 'timeout']);
    expect(summary.same).toBe(1);
  });

  it('sets aside cases the TypeScript side never finishes, unless the candidate hangs too', async () => {
    const hangs = 'input.n === 2 ? (() => { for (;;); })() : input.n';
    const answers = await compare(cases, peer(hangs), peer('input.n'));
    expect(answers).toMatchObject({ compared: 2, same: 2, different: [] });
    expect(answers.oracleTimeouts.map((c) => c.id)).toEqual(['test/2']);

    const both = await compare(cases, peer(hangs), peer(hangs));
    expect(idsOf(both.different)).toEqual(['test/2']);
  });

  it('counts operations the candidate does not have yet', async () => {
    const other = cases.map((c) => ({ ...c, op: 'other' }));
    const summary = await compare(other, peer('0'), peer('0'));
    expect(summary).toMatchObject({ compared: 0, unsupported: { other: 3 } });
  });
});
