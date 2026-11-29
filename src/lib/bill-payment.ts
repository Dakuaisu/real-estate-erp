import { formatMoney } from './format';

/** The receipt form accepts payments against existing electricity and charges only. */
export function billPaymentRefusal(amount: number, outstanding: number | string): string | null {
  const due = Number(outstanding);
  if (!Number.isFinite(due) || due < 0) return 'The bills balance could not be checked. Try again before saving.';
  if (amount <= due) return null;
  return `Only ${formatMoney(due)} is due for electricity and charges. Enter just the amount received for those bills. Mark rent received separately on the lease.`;
}
