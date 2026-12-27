/** Differential runner. See `docs/parity.md`, or run it with --help. */
import { mkdirSync, writeFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { compare, type Difference, type Summary } from './compare.js';
import { CORPUS_DIR, corpusOperations, readCorpus } from './corpus.js';
import { generateCase, generatedOperations } from './generate.js';
import { handwrittenCases } from './handwritten.js';
import { Peer } from './peer.js';
import type { CorpusEntry, ParityCase } from './protocol.js';

const HELP = `Compare another implementation with the TypeScript code.

  npm run parity -- --candidate <executable> [--op <name>]... [--count 1000] [--seed 1]
  npm run parity -- --candidate <executable> --case recur.rule/1/42
  npm run parity -- --write-corpus

  --candidate     program that speaks the line protocol; arguments may follow, split on spaces
  --op            operation to run; may be repeated (default: all)
  --count         generated cases per operation; the stored corpus always runs first
  --seed          the same seed always makes the same cases
  --case          run one generated case, by its id
  --timeout       milliseconds the candidate gets per case (default 5000)
  --show          differences to print in full (default 10)
  --report        write every difference to this file, as JSON lines
  --write-corpus  rebuild test/fixtures/parity from the TypeScript code

Exits 1 if anything differs, 2 if the candidate supported none of the operations.
`;

const ORACLE = [
  process.execPath,
  '--import',
  'tsx',
  new URL('./oracle.ts', import.meta.url).pathname,
] as const;

/** Generated cases kept per operation in the stored corpus. */
const CORPUS_SIZE: Readonly<Record<string, number>> = {
  'recur.rule': 300,
  'recur.series': 150,
  'calendar.expand': 100,
};
const CORPUS_SEED = 20261227;

/**
 * ical.js loops forever on some rules that can never happen (`FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30`),
 * and otherwise answers in milliseconds. Those cases are counted, not compared. Expanding a long
 * series over a date range can honestly take a second or two, so other operations get longer.
 */
const oracleTimeout = (op: string) => (op === 'recur.rule' ? 1000 : 10_000);

const print = (line = '') => process.stdout.write(`${line}\n`);

const { values: args } = parseArgs({
  options: {
    candidate: { type: 'string' },
    op: { type: 'string', multiple: true },
    count: { type: 'string', default: '1000' },
    seed: { type: 'string', default: '1' },
    case: { type: 'string' },
    timeout: { type: 'string', default: '5000' },
    show: { type: 'string', default: '10' },
    report: { type: 'string' },
    'write-corpus': { type: 'boolean', default: false },
    help: { type: 'boolean', default: false },
  },
});

function wholeNumber(name: 'count' | 'seed' | 'timeout' | 'show'): number {
  const value = Number(args[name]);
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new Error(`--${name} must be a whole number`);
  }
  return value;
}

function* casesFor(op: string, seed: number, count: number): Generator<ParityCase> {
  if (corpusOperations().includes(op)) yield* readCorpus(op);
  if (!generatedOperations.includes(op)) return;
  for (let index = 0; index < count; index++) yield generateCase(op, seed, index);
}

function oneCase(id: string): ParityCase {
  const [op = '', seed, index] = id.split('/');
  const stored = corpusOperations().includes(op)
    ? readCorpus(op).find((entry) => entry.id === id)
    : undefined;
  return stored ?? generateCase(op, Number(seed), Number(index));
}

async function writeCorpus(): Promise<void> {
  mkdirSync(CORPUS_DIR, { recursive: true });
  for (const op of generatedOperations) {
    const oracle = new Peer(ORACLE, oracleTimeout(op));
    const cases = [...(handwrittenCases[op] ?? [])];
    for (let i = 0; i < (CORPUS_SIZE[op] ?? 100); i++) cases.push(generateCase(op, CORPUS_SEED, i));
    const lines: string[] = [];
    for (const item of cases) {
      const outcome = await oracle.ask(item);
      if (outcome.kind === 'timeout') continue;
      if (outcome.kind !== 'output') throw new Error(`${item.id}: ${JSON.stringify(outcome)}`);
      const entry: CorpusEntry = { ...item, expected: outcome.output };
      lines.push(JSON.stringify(entry));
    }
    writeFileSync(`${CORPUS_DIR}${op}.jsonl`, `${lines.join('\n')}\n`);
    print(`${op}: ${lines.length} cases`);
    oracle.stop();
  }
}

function show({ case: item, oracle, candidate }: Difference): void {
  print(`\n${item.id}`);
  for (const [key, value] of Object.entries(item.input)) {
    print(`  ${key}: ${String(value).replace(/\r\n/g, '\n    ')}`);
  }
  print(`  TypeScript: ${JSON.stringify(oracle)}`);
  print(`  candidate:  ${JSON.stringify(candidate)}`);
}

function printSummary(op: string, summary: Summary): void {
  const { compared, same, different, oracleTimeouts, unsupported } = summary;
  if (compared === 0 && unsupported[op] !== undefined) {
    print(`${op}: not supported by the candidate yet`);
    return;
  }
  print(`${op}: ${same} of ${compared} the same, ${different.length} different`);
  if (oracleTimeouts.length > 0) {
    print(`  ${oracleTimeouts.length} cases the TypeScript side never finishes`);
  }
  const byTag = new Map<string, number>();
  for (const { case: item } of different) {
    for (const tag of new Set(item.tags)) byTag.set(tag, (byTag.get(tag) ?? 0) + 1);
  }
  const common = [...byTag].sort((a, b) => b[1] - a[1]).slice(0, 12);
  if (common.length > 0) print(`  seen with: ${common.map(([t, n]) => `${t} ${n}`).join(', ')}`);
}

async function run(command: string): Promise<number> {
  const [program = '', ...rest] = command.split(' ').filter(Boolean);
  const candidate = new Peer([program, ...rest], wholeNumber('timeout'));
  const different: Difference[] = [];
  let compared = 0;
  try {
    const sets: [string, Iterable<ParityCase>][] =
      args.case === undefined
        ? (args.op ?? generatedOperations).map((op) => {
            if (!generatedOperations.includes(op)) {
              throw new Error(`Unknown --op ${op}. Known: ${generatedOperations.join(', ')}`);
            }
            return [op, casesFor(op, wholeNumber('seed'), wholeNumber('count'))];
          })
        : [[args.case.split('/')[0] ?? '', [oneCase(args.case)]]];
    for (const [op, cases] of sets) {
      const oracle = new Peer(ORACLE, oracleTimeout(op));
      const summary = await compare(cases, oracle, candidate).finally(() => oracle.stop());
      printSummary(op, summary);
      different.push(...summary.different);
      compared += summary.compared + summary.oracleTimeouts.length;
    }
  } finally {
    candidate.stop();
  }
  different.slice(0, wholeNumber('show')).forEach(show);
  if (args.report !== undefined) {
    writeFileSync(args.report, different.map((d) => `${JSON.stringify(d)}\n`).join(''));
  }
  if (compared === 0) return 2;
  return different.length > 0 ? 1 : 0;
}

if (args['write-corpus']) await writeCorpus();
else if (args.help || args.candidate === undefined) print(HELP);
else process.exitCode = await run(args.candidate);
