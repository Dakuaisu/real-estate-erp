import { formatDate, formatMonthLong, todayInIndiaISO } from './format';
import type { RentPeriod, StatementRentMonth } from './types';

/** Due and unticked, oldest first. The database follow-up uses the same IST cutoff. */
export function unpaidRentMonthsOf(periods: readonly RentPeriod[] | undefined): string[] {
  const today = todayInIndiaISO();
  return (periods ?? [])
    .filter((p) => p.settled_at === null && p.due_date <= today)
    .map((p) => p.period_start)
    .sort();
}

export function rentDueLabel(count: number): string | null {
  if (!(count > 0)) return null;
  return `${count} ${count === 1 ? 'month' : 'months'} of rent due`;
}

/** The same amount-free line is used on screen, in print and in the message. */
export function statementRentLine(month: StatementRentMonth, asOf: string): string {
  const status = month.received
    ? 'received'
    : month.due_date > asOf
      ? `not yet due (due ${formatDate(month.due_date)})`
      : 'not received';
  return `Rent for ${formatMonthLong(month.period_start)}: ${status}`;
}
