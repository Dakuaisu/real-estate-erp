/**
 * The chase queue: who is being reminded, and how far through we are.
 *
 * This exists because the flow deliberately LEAVES THE PAGE. Pressing Message
 * navigates this tab to WhatsApp — that is what keeps the app to one tab
 * instead of one per tenant — so React state is gone by the time the user
 * presses Back, and any position held in a component would reset to the
 * beginning every single time.
 *
 * sessionStorage rather than localStorage: a half-finished round of chasing is
 * not something to resurrect next week, and it is per-tab, so two windows can
 * work through different lists without fighting over one position.
 *
 * Nothing here is written to the database, and that is a decision rather than
 * an omission. A stored record of who was reminded and when is the beginning of
 * the reminder cycles Section 11 rules out. This tracks a single sitting, in
 * one tab, and forgets it when that tab closes.
 */

const KEY = 'rent-collections.chase';

export type ChaseQueue = {
  /** Lease ids, in the order they were listed when chasing started. */
  leaseIds: string[];
  /** How many have been opened or skipped. Equals leaseIds.length when done. */
  position: number;
};

const EMPTY: ChaseQueue = { leaseIds: [], position: 0 };

function read(): ChaseQueue {
  if (typeof window === 'undefined') return EMPTY;
  try {
    const raw = window.sessionStorage.getItem(KEY);
    if (!raw) return EMPTY;
    const parsed: unknown = JSON.parse(raw);
    if (
      typeof parsed !== 'object' ||
      parsed === null ||
      !Array.isArray((parsed as ChaseQueue).leaseIds) ||
      typeof (parsed as ChaseQueue).position !== 'number'
    ) {
      return EMPTY;
    }
    const q = parsed as ChaseQueue;
    // Everything below is defensive against a value edited by hand or left by
    // an older version of this code: a position past the end would render an
    // undefined tenant, and a negative one would loop.
    const leaseIds = q.leaseIds.filter((id): id is string => typeof id === 'string');
    const position = Math.min(Math.max(Math.floor(q.position), 0), leaseIds.length);
    return { leaseIds, position };
  } catch {
    // Malformed JSON, or storage disabled by policy. Starting again is a far
    // better outcome here than throwing inside a render.
    return EMPTY;
  }
}

function write(queue: ChaseQueue): void {
  if (typeof window === 'undefined') return;
  try {
    window.sessionStorage.setItem(KEY, JSON.stringify(queue));
  } catch {
    /* the flow still works, it just will not survive the trip to WhatsApp */
  }
}

export function readChaseQueue(): ChaseQueue {
  return read();
}

export function startChase(leaseIds: string[]): void {
  write({ leaseIds, position: 0 });
}

/**
 * Move on by one, and return the queue as it now stands.
 *
 * Called BEFORE handing over to WhatsApp, never after. The browser is about to
 * leave this page, so anything deferred to a promise or an unload handler is a
 * coin toss — and getting it wrong means Back lands on the tenant just messaged
 * and they get chased twice.
 */
export function advanceChase(): ChaseQueue {
  const q = read();
  const next = { leaseIds: q.leaseIds, position: Math.min(q.position + 1, q.leaseIds.length) };
  write(next);
  return next;
}

/** Step back one, for a mis-tap. */
export function rewindChase(): ChaseQueue {
  const q = read();
  const next = { leaseIds: q.leaseIds, position: Math.max(q.position - 1, 0) };
  write(next);
  return next;
}

export function clearChase(): void {
  if (typeof window === 'undefined') return;
  try {
    window.sessionStorage.removeItem(KEY);
  } catch {
    /* nothing to do */
  }
}

/**
 * What a follow-up row owes, as one short phrase.
 *
 * Two debts, described the two ways they are actually known: electricity and
 * charges in rupees, rent in months. Since 20260822000800 this system does not
 * hold what rent is worth, so `total_outstanding` is utilities only — printing
 * it alone would show ₹0.00 against a tenant three months behind on rent, which
 * is the most misleading number the collections screen could possibly show.
 *
 * Returns the money and the months separately so the caller can style them; the
 * two are never added together, because they are not the same kind of thing.
 */
export function owedSummary(totalOutstanding: number, unpaidRentMonths: string[] | null | undefined) {
  const money = Number(totalOutstanding) || 0;
  const months = unpaidRentMonths?.length ?? 0;
  return {
    money,
    months,
    /** "2 months rent", "1 month rent", or null when nothing is owed on rent. */
    rentLabel: months === 0 ? null : months === 1 ? '1 month rent' : `${months} months rent`,
    /** True when there is genuinely nothing to show a figure for. */
    moneyOnly: months === 0,
  };
}
