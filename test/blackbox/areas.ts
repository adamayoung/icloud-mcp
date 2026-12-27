import { it } from 'vitest';

/**
 * The tool areas the server under test doesn't have yet, from BLACKBOX_PENDING: `calendar,mail`. The
 * Swift port gains its areas one at a time, so this lets the rest of the suite hold it to what it
 * has. It can't hide a finished area: once a server lists a tool of one that is still named here, the
 * tool list no longer matches and the suite fails until the name is taken out.
 */
const pending = (process.env.BLACKBOX_PENDING ?? '').split(',').filter((area) => area !== '');

if (pending.length > 0 && process.env.BLACKBOX_SERVER === undefined) {
  throw new Error(
    'BLACKBOX_PENDING is only for another server: the TypeScript one has every area.',
  );
}

/** Whether the server should have this tool. Tools are named after their area. */
export const isExpected = (tool: string) => !pending.some((area) => tool.startsWith(`${area}_`));

/** `it`, for a test that calls these tools. Skipped while one of their areas is pending. */
export const itWith = (...tools: string[]) => it.skipIf(!tools.every(isExpected));
