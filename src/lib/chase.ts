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
