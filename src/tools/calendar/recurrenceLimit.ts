import ICAL from 'ical.js';

/**
 * How many dates ical.js may try for one occurrence before the rule is taken to have no more. The
 * rarest daily rules that do repeat (29 February on a given weekday) need about 15,000.
 */
export const MAX_STEPS_PER_OCCURRENCE = 50_000;
/** The same for a whole series, so a rule that hits just often enough can't run for minutes. */
export const MAX_STEPS = 250_000;

/** The two methods the limit wraps, with a `next` that says it can return null (it does). */
interface IteratorMethods {
  check_contracting_rules: (this: IcalIterator) => boolean;
  next: (this: IcalIterator, again?: boolean) => InstanceType<typeof ICAL.Time> | null;
}
type IcalIterator = InstanceType<typeof ICAL.RecurIterator>;

class RuleExhaustedError extends Error {}

interface Search {
  sinceLast: number;
  total: number;
}

const searches = new WeakMap<object, Search>();

/**
 * Make ical.js give up on a rule that can never happen again, such as every day in February that
 * is the 30th. It does so for monthly and yearly rules, but steps through faster ones forever, in
 * one synchronous call that would freeze the whole server. Any invitation or subscribed feed can
 * carry such a rule, in an event or in a VTIMEZONE, so the limit goes on ical.js's own iterator.
 *
 * The series then ends, as it does for monthly and yearly rules: the occurrences already found
 * (at least the event's own start) are kept.
 */
export function limitRecurrenceSearch(): void {
  const iterator = ICAL.RecurIterator.prototype as unknown as IteratorMethods;
  if (searches.has(iterator)) return;
  searches.set(iterator, { sinceLast: 0, total: 0 });

  const matchesRule = iterator.check_contracting_rules;
  iterator.check_contracting_rules = function (this: IcalIterator) {
    let search = searches.get(this);
    if (search === undefined) searches.set(this, (search = { sinceLast: 0, total: 0 }));
    // Counted even when the date fits: ical.js also passes over the ones before the series starts.
    search.sinceLast++;
    search.total++;
    if (search.sinceLast > MAX_STEPS_PER_OCCURRENCE || search.total > MAX_STEPS) {
      throw new RuleExhaustedError();
    }
    return matchesRule.call(this);
  };

  const next = iterator.next;
  iterator.next = function (this: IcalIterator, again?: boolean) {
    try {
      const time = next.call(this, again);
      const search = searches.get(this);
      if (search !== undefined) search.sinceLast = 0;
      return time;
    } catch (error) {
      if (!(error instanceof RuleExhaustedError)) throw error;
      this.completed = true;
      return null;
    }
  };
}
