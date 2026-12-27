import { isDeepStrictEqual } from 'node:util';
import type { Outcome, Peer } from './peer.js';
import type { ParityCase } from './protocol.js';

export interface Difference {
  case: ParityCase;
  oracle: Outcome;
  candidate: Outcome;
}

export interface Summary {
  compared: number;
  same: number;
  different: Difference[];
  /** Cases the TypeScript side never finishes, so there is nothing to compare with. */
  oracleTimeouts: ParityCase[];
  /** Operations the candidate doesn't answer yet, with how many cases were skipped. */
  unsupported: Record<string, number>;
}

/** Put every case to both sides and collect the ones they answer differently. */
export async function compare(
  cases: Iterable<ParityCase>,
  oracle: Peer,
  candidate: Peer,
): Promise<Summary> {
  const summary: Summary = {
    compared: 0,
    same: 0,
    different: [],
    oracleTimeouts: [],
    unsupported: {},
  };
  for (const item of cases) {
    const [expected, actual] = await Promise.all([oracle.ask(item), candidate.ask(item)]);
    if (actual.kind === 'unsupported') {
      summary.unsupported[item.op] = (summary.unsupported[item.op] ?? 0) + 1;
      continue;
    }
    if (expected.kind === 'timeout') {
      summary.oracleTimeouts.push(item);
      // The Swift side has no excuse for hanging just because ical.js does.
      if (actual.kind === 'output') continue;
    } else if (expected.kind !== 'output') {
      throw new Error(`The TypeScript side failed on ${item.id}: ${JSON.stringify(expected)}`);
    }
    summary.compared++;
    if (expected.kind === 'output' && isDeepStrictEqual(expected, actual)) summary.same++;
    else summary.different.push({ case: item, oracle: expected, candidate: actual });
  }
  return summary;
}
