import { calendarExpand, recurRule, recurSeries } from './recurrence.js';

/** Every operation the TypeScript side answers, by name. */
export const operations: Readonly<Record<string, (input: unknown) => unknown>> = {
  'recur.rule': recurRule,
  'recur.series': recurSeries,
  'calendar.expand': calendarExpand,
};

/** The answer as it looks after a trip through JSON, so stored and live answers compare equal. */
export function answer(op: string, input: unknown): unknown {
  const operation = operations[op];
  if (operation === undefined) throw new Error(`Unknown operation: ${op}`);
  return JSON.parse(JSON.stringify(operation(input))) as unknown;
}
