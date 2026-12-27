/** `<now>` for a UTC time within ten minutes of this one. Any other time means something. */
const now = (time: string) => {
  const [, year, month, day, hour, minute, second] =
    /^(\d{4})-?(\d\d)-?(\d\d)T(\d\d):?(\d\d):?(\d\d)/.exec(time)?.map(Number) ?? [];
  const at = Date.UTC(year ?? 0, (month ?? 1) - 1, day, hour, minute, second);
  return Math.abs(at - Date.now()) < 600_000 ? '<now>' : time;
};

/**
 * Leaves out of an answer what is different on every run, so the rest can be stored: tokens,
 * the ids of new items, when something happened, how long it took and where the fakes listen.
 * Keys are sorted, because JSON says nothing about their order.
 */
export function normalise(value: unknown): unknown {
  const ids = new Map<string, string>();
  const text = (raw: string) =>
    raw
      .replace(/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/gi, (id) => {
        const known = ids.get(id.toLowerCase()) ?? `<id ${ids.size + 1}>`;
        ids.set(id.toLowerCase(), known);
        return known;
      })
      .replace(/\d{4}-?\d\d-?\d\dT\d\d:?\d\d:?\d\d(?:\.\d+)?Z/g, now)
      .replace(/(PRODID:-\/\/icloud-mcp\/\/)[^/]+/g, '$1<version>')
      .replace(/Try again in \d+ seconds/, 'Try again in <n> seconds')
      .replace(/https?:\/\/127\.0\.0\.1:\d+/g, '<server>')
      .replace(/^(127\.0\.0\.1:\d+|(\w+-)?(caldav|contacts)\.icloud\.com)$/, '<host>');
  const walk = (item: unknown, key?: string): unknown => {
    if (key === 'confirmToken' || key === 'cursor') return `<${key}>`;
    if (key === 'expiresAt' || (key === 'since' && item !== null)) return '<time>';
    if (key === 'ms' || key === 'totalMs') return '<ms>';
    if (typeof item === 'string') return text(item);
    if (Array.isArray(item)) return item.map((each) => walk(each));
    if (typeof item !== 'object' || item === null) return item;
    return Object.fromEntries(
      Object.entries(item)
        .sort(([a], [b]) => (a < b ? -1 : 1))
        .map(([name, each]) => [name, walk(each, name)]),
    );
  };
  return walk(value);
}

export const stored = (value: unknown) => `${JSON.stringify(normalise(value), null, 2)}\n`;
