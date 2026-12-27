/**
 * The line protocol both sides of a differential run speak: one JSON request per line on stdin, one
 * JSON reply per line on stdout. `docs/parity.md` describes every operation for the Swift side.
 */
export interface ParityCase {
  id: string;
  op: string;
  input: Record<string, unknown>;
  /** What the case exercises, for grouping differences. Neither side needs to read it. */
  tags?: string[];
}

/** `unsupported` answers an operation this side doesn't have. */
export type ParityReply = { id: string; output: unknown } | { id: string; unsupported: true };

/** A case with the answer the TypeScript code gives, as stored in `test/fixtures/parity`. */
export interface CorpusEntry extends ParityCase {
  expected: unknown;
}

/** How a list of occurrences ended. */
export type End =
  /** The series is finished. */
  | 'complete'
  /** The case's `limit` was reached; nothing after it was asked for. */
  | 'limit'
  /** Something threw, while parsing or part-way through. What came before it is still listed. */
  | 'error';
