import ICAL from 'ical.js';

/**
 * How many dates in a row may fail a rule before it is taken to have no more. The rarest daily
 * rules that do repeat (29 February on a given weekday) need about 15,000.
 */
export const MAX_FRUITLESS_STEPS = 50_000;
/** The same for a whole series, so a rule that hits just often enough can't run for minutes. */
export const MAX_TOTAL_FRUITLESS_STEPS = 250_000;

/** The two methods the limit wraps, with a `next` that says it can return null (it does). */
interface IteratorMethods {
  check_contracting_rules: (this: IcalIterator) => boolean;
  next: (this: IcalIterator, again?: boolean) => InstanceType<typeof ICAL.Time> | null;
}
type IcalIterator = InstanceType<typeof ICAL.RecurIterator>;

class RuleExhaustedError extends Error {}

interface Search {
  inARow: number;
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
  searches.set(iterator, { inARow: 0, total: 0 });

  const matchesRule = iterator.check_contracting_rules;
  iterator.check_contracting_rules = function (this: IcalIterator) {
    let search = searches.get(this);
    if (search === undefined) searches.set(this, (search = { inARow: 0, total: 0 }));
    if (matchesRule.call(this)) {
      search.inARow = 0;
      return true;
    }
    search.inARow++;
    search.total++;
    if (search.inARow > MAX_FRUITLESS_STEPS || search.total > MAX_TOTAL_FRUITLESS_STEPS) {
      throw new RuleExhaustedError();
    }
    return false;
  };

  const next = iterator.next;
  iterator.next = function (this: IcalIterator, again?: boolean) {
    try {
      return next.call(this, again);
    } catch (error) {
      if (!(error instanceof RuleExhaustedError)) throw error;
      this.completed = true;
      return null;
    }
  };
}
