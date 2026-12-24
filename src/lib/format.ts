/** Display formatting. Indian conventions throughout: rupees, lakh grouping, d MMM yyyy. */

const inr0 = new Intl.NumberFormat('en-IN', {
  style: 'currency',
  currency: 'INR',
  maximumFractionDigits: 0,
});

const inr2 = new Intl.NumberFormat('en-IN', {
  style: 'currency',
  currency: 'INR',
  minimumFractionDigits: 2,
  maximumFractionDigits: 2,
});

/** ₹50,000 — paise shown only when there are any. */
export function formatMoney(value: number | string | null | undefined): string {
  const n = typeof value === 'string' ? Number(value) : (value ?? 0);
  if (!Number.isFinite(n)) return '₹0';
  return Number.isInteger(n) ? inr0.format(n) : inr2.format(n);
}

const dateFmt = new Intl.DateTimeFormat('en-IN', {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
});

const dayMonthFmt = new Intl.DateTimeFormat('en-IN', { day: 'numeric', month: 'short' });

function parseISODate(iso: string): Date {
  // Date-only strings are parsed as UTC midnight; build a local date instead so
  // the day never shifts backwards when rendering in IST.
  const [y, m, d] = iso.slice(0, 10).split('-').map(Number);
  return new Date(y, (m ?? 1) - 1, d ?? 1);
}

/** 5 Jun 2026 */
export function formatDate(iso: string | null | undefined): string {
  if (!iso) return '—';
  return dateFmt.format(parseISODate(iso));
}

/**
 * 5 Jun 2026, for a timestamptz rather than a date column.
 *
 * formatDate slices the first ten characters, which is exactly right for a
 * `date` and wrong for an instant: documents.uploaded_at comes back as
 * 2026-08-08T19:30:00+00:00 for a file added at 01:00 IST on the 9th, and the
 * slice takes the UTC day. Same reasoning as the p_as_of defaults in
 * 20260808000500 — the Indian calendar day is the one the user means.
 */
export function formatInstantDate(iso: string | null | undefined): string {
  if (!iso) return '—';
  const t = Date.parse(iso);
  if (Number.isNaN(t)) return formatDate(iso);
  return new Intl.DateTimeFormat('en-IN', {
    timeZone: 'Asia/Kolkata',
    day: 'numeric',
    month: 'short',
    year: 'numeric',
  }).format(new Date(t));
}

/** 5 Jun */
export function formatDayMonth(iso: string | null | undefined): string {
  if (!iso) return '—';
  return dayMonthFmt.format(parseISODate(iso));
}

/*
 * Built once, like the four above it.
 *
 * This one was constructing an Intl.DateTimeFormat on every call, and it is by
 * far the most-called formatter in the app: BalanceBreakdown renders the ledger
 * twice (mobile cards and a desktop table), so a lease with the full 36 periods
 * on screen was resolving the en-IN locale 72 times per render, the lease page
 * another 24 for its meter readings, and the charge and reading forms once per
 * keystroke. Locale resolution is one of the more expensive things in the Intl
 * API and none of it varies.
 */
const periodFmt = new Intl.DateTimeFormat('en-IN', { month: 'short', year: 'numeric' });

/** "Jun 2026" for a rent period, from its period_start. */
export function formatPeriod(periodStart: string): string {
  return periodFmt.format(parseISODate(periodStart));
}

/**
 * A complete "YYYY-MM", which is the only thing that may be formatted as a month
 * or sent to the database as one.
 *
 * Other things do arrive. `<input type="month">` reports '' for a field that is
 * blank OR half-typed, browsers that show it as a plain text box pass anything
 * through, and the tenant statement also reads ?month= off the address bar.
 * formatPeriod turns '' into "Jan 1900" and throws on "2026/12".
 *
 * On the statement '' was the dangerous one: it is falsy, so p_month went null
 * and the RPC returned the whole-account statement — under a toggle still
 * reading "One month", above a heading that had relabelled itself "Account
 * statement". Those two documents state different bottom lines on purpose, and
 * that one is argued over with a tenant holding their own copy.
 *
 * It is also not nullish, so `forMonth ?? 'account'` did not catch it and the
 * state got its own cache entry keyed '' holding a second copy of the account
 * statement.
 */
export function isMonthValue(value: string | null): value is string {
  return value !== null && /^\d{4}-(0[1-9]|1[0-2])$/.test(value);
}

/*
 * The same month spelled out, for the one place a period is read by somebody
 * outside the office: a WhatsApp reminder. "Aug 2026" is how a ledger writes a
 * period; "August 2026" is how you say it to a tenant.
 *
 * The year is kept rather than dropped. A tenant chased in January for the rent
 * of "November" should not have to work out which November.
 */
const monthLongFmt = new Intl.DateTimeFormat('en-IN', { month: 'long', year: 'numeric' });

/** "June 2026" — a rent period as it appears in a message to a tenant. */
export function formatMonthLong(periodStart: string): string {
  return monthLongFmt.format(parseISODate(periodStart));
}

/** Today in the user's locale as yyyy-mm-dd, for date input defaults. */
export function todayISO(): string {
  const now = new Date();
  const y = now.getFullYear();
  const m = String(now.getMonth() + 1).padStart(2, '0');
  const d = String(now.getDate()).padStart(2, '0');
  return `${y}-${m}-${d}`;
}

const indianDateParts = new Intl.DateTimeFormat('en-IN', {
  timeZone: 'Asia/Kolkata',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
});

/** The calendar day used by India's billing rules, independent of the device timezone. */
export function todayInIndiaISO(): string {
  const parts = indianDateParts.formatToParts(new Date());
  return ['year', 'month', 'day'].map((type) => parts.find((part) => part.type === type)?.value).join('-');
}

/** "12 days late" / "Today" — plain words, no jargon. */
export function formatLateness(daysLate: number): string {
  if (daysLate <= 0) return 'Today';
  if (daysLate === 1) return '1 day late';
  return `${daysLate} days late`;
}

/** 1st, 2nd, 3rd, 4th … for a lease's due day. */
export function ordinal(n: number): string {
  const s = ['th', 'st', 'nd', 'rd'];
  const v = n % 100;
  return n + (s[(v - 20) % 10] ?? s[v] ?? s[0]);
}

/*
 * Date arithmetic on ISO date strings.
 *
 * These exist because `new Date('2026-03-31T00:00:00')` is parsed as LOCAL
 * midnight, and `.toISOString()` then converts to UTC. In India that is 18:30
 * the PREVIOUS day, so `.slice(0, 10)` silently hands back yesterday. Measured
 * under TZ=Asia/Kolkata against the helpers this replaces:
 *
 *     dayAfter('2026-03-31')    = 2026-03-31   should be 2026-04-01
 *     previousDay('2026-04-01') = 2026-03-30   should be 2026-03-31
 *     addYears('2026-04-01', 1) = 2027-03-30   should be 2027-04-01
 *
 * and all three are correct under TZ=UTC, which is why CI never saw it and the
 * renewal screen has been writing the wrong dates onto every agreement.
 *
 * The fix is to never let a timezone into the calculation at all: split the
 * string into numbers, do the arithmetic in UTC where no offset exists, and
 * format from the UTC parts. Date.UTC normalises overflow for us, so 31 January
 * plus one day is 1 February without a special case.
 */
function toISO(d: Date): string {
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(
    d.getUTCDate(),
  ).padStart(2, '0')}`;
}

function parts(iso: string): [number, number, number] {
  const [y, m, d] = iso.slice(0, 10).split('-').map(Number);
  return [y ?? 1970, (m ?? 1) - 1, d ?? 1];
}

/** n days on from an ISO date. Negative goes back. */
export function addDays(iso: string, n: number): string {
  const [y, m, d] = parts(iso);
  return toISO(new Date(Date.UTC(y, m, d + n)));
}

/** The day after. */
export function dayAfter(iso: string): string {
  return addDays(iso, 1);
}

/** The day before. */
export function previousDay(iso: string): string {
  return addDays(iso, -1);
}

/**
 * n months on, clamped to the end of the target month.
 *
 * Clamped, because `setMonth` overflows: 31 January plus one month is 31
 * February, which JavaScript rolls forward to 3 March. A lock-in that started
 * on the 31st ends on the last day of its month, not three days into the next
 * one.
 */
export function addMonths(iso: string, n: number): string {
  const [y, m, d] = parts(iso);
  const lastDayOfTarget = new Date(Date.UTC(y, m + n + 1, 0)).getUTCDate();
  return toISO(new Date(Date.UTC(y, m + n, Math.min(d, lastDayOfTarget))));
}

/** n years on, clamped the same way (29 February plus a year is 28 February). */
export function addYears(iso: string, n: number): string {
  return addMonths(iso, n * 12);
}

/**
 * The usual Indian eleven/twelve-month term: the day before the anniversary.
 *
 * Deliberately NOT built from addYears, and the reason is worth stating because
 * I got it wrong twice before writing it this way.
 *
 * addYears clamps: 29 February plus a year is 28 February. That is right for a
 * lock-in end date, which is what addYears exists for. It is wrong here, because
 * the day we want is the one BEFORE the anniversary, and clamping the
 * anniversary down by a day drags the answer down with it:
 *
 *   addDays(addYears('2024-02-29', 1), -1)  = 2025-02-27   a day short
 *   addYears(addDays('2027-03-01', -1), 1)  = 2028-02-28   a day short
 *
 * The first was the original bug. The second was my first attempt at fixing it —
 * it repaired the leap-day start and broke the 1 March start in a leap year,
 * which the added test caught. Reordering two clamped operations cannot be
 * right, because the clamp itself is the thing that does not belong.
 *
 * So: let the anniversary OVERFLOW rather than clamp — Date.UTC turns
 * 29 February 2025 into 1 March 2025 — and then step back one day. Every case
 * lands correctly, including both of the ones above.
 */
export function oneYearLess(iso: string): string {
  const [y, m, d] = parts(iso);
  return toISO(new Date(Date.UTC(y + 1, m, d - 1)));
}

/**
 * A money figure typed by a person, or null if it is not one.
 *
 * The amount fields on these forms are `type="text"` on purpose — a numeric
 * keypad on a phone is worth more than the browser's spinner — so what arrives
 * is whatever somebody typed. `Number('50,000')` is NaN, which serialises to
 * null over PostgREST and comes back as a not-null violation quoted verbatim at
 * the user: a message about a column, for a field they filled in correctly by
 * the conventions of the country the app is written for.
 *
 * Rupee signs, commas, spaces and non-breaking spaces are stripped, because all
 * four turn up when a figure is pasted from a message or a spreadsheet. A blank
 * field is null rather than zero — "not entered" and "nothing" are different
 * answers, and only the caller knows which one is allowed.
 */
export function parseMoney(input: string | null | undefined): number | null {
  if (input == null) return null;
  const cleaned = input.replace(/[₹,\s ]/g, '');
  if (cleaned === '') return null;
  const n = Number(cleaned);
  return Number.isFinite(n) ? n : null;
}

/**
 * Text that is neither blank nor a figure. parseMoney returns null for both, so
 * a form that stores null as "not set" has to refuse this first.
 */
export function isUnreadableMoney(input: string): boolean {
  return input.trim() !== '' && parseMoney(input) === null;
}

/** Units between two meter readings, to the two decimals meter_readings stores. */
export function unitsBetween(opening: number, closing: number): number {
  return Math.round((closing - opening) * 100) / 100;
}

/** parseMoney, but only accepts a figure greater than zero. */
export function parsePositiveMoney(input: string | null | undefined): number | null {
  const n = parseMoney(input);
  return n != null && n > 0 ? n : null;
}
