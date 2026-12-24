import { describe, expect, it } from 'vitest';

import { friendlyDbError, mapDbError } from './errors';

import {
  addDays,
  addMonths,
  addYears,
  dayAfter,
  isMonthValue,
  isUnreadableMoney,
  oneYearLess,
  parseMoney,
  parsePositiveMoney,
  previousDay,
  unitsBetween,
} from './format';

/*
 * These are the tests that would have caught the renewal date bug.
 *
 * The helpers they replace did their arithmetic through
 * `new Date(iso + 'T00:00:00')` and `toISOString().slice(0, 10)`: local
 * midnight in, UTC out. India is UTC+5:30, so local midnight is 18:30 the
 * previous day in UTC and every result came back a day early. Every renewal was
 * dated wrong, and because `startDate = dayAfter(old.end_date)` returned the old
 * lease's own end date, every renewal was also recorded as an early termination
 * with a reason written against it.
 *
 * None of that was visible in CI, because CI runs in UTC and all three helpers
 * are correct there.
 */

describe('the suite is actually running in Indian time', () => {
  it('has a UTC+05:30 offset, or nothing below proves anything', () => {
    // getTimezoneOffset is minutes BEHIND UTC, so +5:30 reads as -330.
    expect(new Date('2026-06-15T12:00:00Z').getTimezoneOffset()).toBe(-330);
  });
});

describe('addDays', () => {
  it('crosses a month end', () => {
    expect(addDays('2026-03-31', 1)).toBe('2026-04-01');
  });

  it('crosses a year end in both directions', () => {
    expect(addDays('2026-12-31', 1)).toBe('2027-01-01');
    expect(addDays('2026-01-01', -1)).toBe('2025-12-31');
  });

  it('handles a leap day', () => {
    expect(addDays('2024-02-28', 1)).toBe('2024-02-29');
    expect(addDays('2024-02-29', 1)).toBe('2024-03-01');
    expect(addDays('2026-02-28', 1)).toBe('2026-03-01');
  });

  it('is a no-op at zero', () => {
    expect(addDays('2026-07-04', 0)).toBe('2026-07-04');
  });

  it('gives the same answer for every day of a year', () => {
    // A day-by-day walk, so a single off-by-one anywhere in the calendar shows
    // up rather than only at the four dates somebody thought to write down.
    let iso = '2025-12-25';
    for (let i = 0; i < 400; i++) {
      const next = addDays(iso, 1);
      expect(previousDay(next)).toBe(iso);
      iso = next;
    }
    expect(iso).toBe('2027-01-29');   // 2025-12-25 + 400 days
  });
});

describe('dayAfter and previousDay', () => {
  it('returns the next day, not the same day', () => {
    // The exact reproduction: this returned '2026-03-31' in IST.
    expect(dayAfter('2026-03-31')).toBe('2026-04-01');
  });

  it('returns the previous day, not two days back', () => {
    expect(previousDay('2026-04-01')).toBe('2026-03-31');
  });

  it('no longer makes every renewal look like an early termination', () => {
    // renew/page.tsx sets startDate = dayAfter(old.end_date) and then warns if
    // startDate <= old.end_date. That comparison was true for every renewal.
    const oldEndDate = '2026-03-31';
    const startDate = dayAfter(oldEndDate);
    expect(startDate <= oldEndDate).toBe(false);
  });
});

describe('addMonths', () => {
  it('keeps the day of the month when it exists', () => {
    expect(addMonths('2026-01-15', 12)).toBe('2027-01-15');
    expect(addMonths('2026-01-15', 1)).toBe('2026-02-15');
  });

  it('clamps rather than overflowing into the next month', () => {
    // setMonth would have made this 3 March: a lock-in that began on 31 January
    // does not end three days into March.
    expect(addMonths('2026-01-31', 1)).toBe('2026-02-28');
    expect(addMonths('2024-01-31', 1)).toBe('2024-02-29');
    expect(addMonths('2026-05-31', 1)).toBe('2026-06-30');
  });

  it('goes backwards too', () => {
    expect(addMonths('2026-03-31', -1)).toBe('2026-02-28');
  });

  it('gives the lock-in end date the lease page shows', () => {
    // MED-1: start 2026-01-15 plus a 12-month lock-in rendered as 14 Jan 2027,
    // telling the tenant their lock-in ended a day before it did.
    expect(addMonths('2026-01-15', 12)).toBe('2027-01-15');
  });
});

describe('addYears and oneYearLess', () => {
  it('lands on the same date a year on', () => {
    expect(addYears('2026-04-01', 1)).toBe('2027-04-01');
  });

  it('clamps 29 February', () => {
    expect(addYears('2024-02-29', 1)).toBe('2025-02-28');
  });

  it('gives the usual eleven/twelve-month term', () => {
    expect(oneYearLess('2026-04-01')).toBe('2027-03-31');
    expect(oneYearLess('2026-01-01')).toBe('2026-12-31');
  });

  /*
   * The composition, which neither test above reaches.
   *
   * addYears clamps 29 February to 28 February and the clamp is right; taking
   * the day off AFTERWARDS gave 27 February, so the renew screen proposed a term
   * a day short. Both halves passed their own tests. Only the pair is wrong,
   * which is the whole reason this case is here.
   */
  it('does not lose a day when the term starts on 29 February', () => {
    expect(oneYearLess('2024-02-29')).toBe('2025-02-28');
    expect(oneYearLess('2028-02-29')).toBe('2029-02-28');
  });

  /*
   * A 1 March start, where the term ends on the last day of February — 28th in
   * an ordinary year, 29th in a leap one. This is the case that caught my first
   * attempt at fixing the one above: subtracting the day before adding the year
   * fixes 29 February and breaks this, because addYears clamps and the clamp is
   * what does not belong. Both live here so neither can be traded for the other.
   */
  it('still ends on the last day of February for a 1 March start', () => {
    expect(oneYearLess('2025-03-01')).toBe('2026-02-28');
    expect(oneYearLess('2027-03-01')).toBe('2028-02-29');
  });

  it('leaves month ends and year ends alone', () => {
    expect(oneYearLess('2026-03-31')).toBe('2027-03-30');
    expect(oneYearLess('2026-12-31')).toBe('2027-12-30');
    expect(oneYearLess('2026-07-01')).toBe('2027-06-30');
  });
});

describe('parseMoney', () => {
  it('reads a plain figure', () => {
    expect(parseMoney('50000')).toBe(50000);
    expect(parseMoney('1234.56')).toBe(1234.56);
  });

  it('reads the way an Indian keyboard actually produces it', () => {
    // `Number('50,000')` is NaN, which reached the database as null and came
    // back as a not-null violation shown to the user verbatim.
    expect(parseMoney('50,000')).toBe(50000);
    expect(parseMoney('₹50,000')).toBe(50000);
    expect(parseMoney('1,00,000')).toBe(100000);
    expect(parseMoney(' 2500 ')).toBe(2500);
    expect(parseMoney('2 500')).toBe(2500);
  });

  it('says null rather than NaN', () => {
    expect(parseMoney('abc')).toBeNull();
    expect(parseMoney('12abc')).toBeNull();
    expect(parseMoney('')).toBeNull();
    expect(parseMoney('   ')).toBeNull();
    expect(parseMoney(null)).toBeNull();
    expect(parseMoney(undefined)).toBeNull();
  });

  it('distinguishes "nothing entered" from "zero"', () => {
    expect(parseMoney('')).toBeNull();
    expect(parseMoney('0')).toBe(0);
  });

  it('parsePositiveMoney rejects zero and negatives', () => {
    expect(parsePositiveMoney('0')).toBeNull();
    expect(parsePositiveMoney('-100')).toBeNull();
    expect(parsePositiveMoney('100')).toBe(100);
  });
});

describe('isMonthValue', () => {
  it('accepts only a complete month', () => {
    expect(isMonthValue('2026-12')).toBe(true);
    // '' is what a blank or half-typed month field reports; the rest can be typed
    // where the browser shows the field as a plain text box.
    for (const value of [null, '', '2026', '2026/12', '2026-13', 'Dec 2026']) {
      expect(isMonthValue(value)).toBe(false);
    }
  });
});

describe('unitsBetween', () => {
  it('gives the two decimals the database stores', () => {
    // 4390.3 - 4210.5 is 179.80000000000018 in floating point.
    expect(unitsBetween(4210.5, 4390.3)).toBe(179.8);
    expect(unitsBetween(100, 250)).toBe(150);
  });
});

describe('isUnreadableMoney', () => {
  it('flags text that parseMoney would silently turn into "not set"', () => {
    for (const typed of ['50k', 'Rs 300000', '12abc', '₹']) {
      expect(isUnreadableMoney(typed)).toBe(true);
    }
  });

  it('accepts a blank field and any figure parseMoney can read', () => {
    for (const typed of ['', '   ', '0', '₹50,000', '1234.56']) {
      expect(isUnreadableMoney(typed)).toBe(false);
    }
  });
});

describe('the money a person actually types', () => {
  /*
   * These are the exact strings the polish audit found being fed to Number().
   * Every one of them is an ordinary way to write money in India, and every one
   * of them is NaN to Number() — which on the renewal screen meant JSON sent
   * null, renew_lease coalesced to the old rent, and the agreement was renewed
   * at last year's figure with no error shown at all.
   */
  const typed = ['55,000', '₹55,000', '₹55000', ' 55000 ', '55,00,000'];

  it('reads every shape a rent increase arrives in', () => {
    for (const input of typed) {
      expect(parsePositiveMoney(input)).toBeGreaterThan(0);
      expect(Number.isFinite(parsePositiveMoney(input)!)).toBe(true);
    }
    expect(parsePositiveMoney('55,000')).toBe(55000);
    expect(parsePositiveMoney('₹55,00,000')).toBe(5500000);
  });

  it('is what Number() is not', () => {
    /*
     * The bug, stated as a test. Number() copes with surrounding whitespace —
     * ' 55000 ' is fine — so the padded case is deliberately not in this list.
     * What defeats it is the grouping comma and the rupee sign, which is to say
     * every way an Indian user actually writes an amount.
     */
    for (const input of ['55,000', '₹55,000', '₹55000', '55,00,000']) {
      expect(Number.isNaN(Number(input))).toBe(true);
      expect(parsePositiveMoney(input)).not.toBeNull();
    }
    expect(Number(' 55000 ')).toBe(55000);
  });

  it('still refuses what is not money, so blank stays distinguishable', () => {
    expect(parsePositiveMoney('')).toBeNull();
    expect(parsePositiveMoney('abc')).toBeNull();
    expect(parsePositiveMoney('0')).toBeNull();
    expect(parsePositiveMoney('-500')).toBeNull();
    // parseMoney allows zero and negatives; only the positive variant does not.
    expect(parseMoney('0')).toBe(0);
  });
});

describe('friendlyDbError', () => {
  it.each([
    ['duplicate key violates "rent_periods_lease_period_uk"', 'A rent period for that month already exists'],
    ['update violates "leases_expected_date_horizon_chk"', 'within the next two years'],
    ['duplicate key violates "electricity_readings_lease_period_uk"', 'A meter reading already exists'],
    ['new row violates "lease_parties_phone_chk"', 'phone number with a country code'],
    ['This agreement has already been renewed', 'Open the replacement agreement'],
    ['Whether an agreement has been renewed is set by renewing it, not by hand', 'set by renewing it, not by hand'],
    ['Only the owner can undo a rent tick', 'Only the owner can undo a rent tick'],
    ['A rent tick cannot be re-dated or re-assigned. Ask the owner to undo it', 'Ask the owner to undo it'],
  ])('explains %s', (raw, expected) => {
    expect(friendlyDbError(raw)).toContain(expected);
    expect(friendlyDbError(raw)).not.toContain('(ref ');
  });

  it('names the duplicate-payment guards rather than showing a reference', () => {
    const dup =
      'duplicate key value violates unique constraint "payments_no_same_day_duplicate"';
    expect(friendlyDbError(dup)).toContain('already recorded');
    expect(friendlyDbError(dup)).not.toMatch(/ref [0-9a-f]{4}/);
    const dep =
      'duplicate key value violates unique constraint "deposit_entries_no_same_day_duplicate"';
    expect(friendlyDbError(dep)).toContain('already recorded');
  });

  it('is not safe to apply twice, which is why callers must not', () => {
    /*
     * lib/rpc.ts maps the message before throwing. Five screens used to map it
     * again, and mapping a mapped message destroys it: the sentence no longer
     * matches any branch and falls through to the generic one with a reference.
     * The most costly instance was the dropped mobile signal on the home page.
     */
    const good = friendlyDbError('TypeError: Failed to fetch');
    expect(good).toContain('Check your connection');
    expect(friendlyDbError(good)).not.toContain('Check your connection');
    expect(friendlyDbError(good)).toMatch(/ref [0-9a-f]{4}/);
  });

  it('explains the failures a user can act on', () => {
    expect(friendlyDbError('new row violates row-level security policy for table "leases"')).toBe(
      'You do not have permission to do that.',
    );
    expect(friendlyDbError('TypeError: Failed to fetch')).toContain('Check your connection');
    expect(
      friendlyDbError('duplicate key value violates unique constraint "units_property_label_uk"'),
    ).toContain('already used in this property');
  });

  it('maps the live column-scope messages, not the one that was replaced', () => {
    // LOW-3: this branch matched wording the database stopped raising four
    // migrations ago, while both live messages fell through to the raw text.
    expect(friendlyDbError('A lease record cannot be re-identified')).toContain(
      'cannot be moved to a different unit',
    );
    expect(friendlyDbError('Not authorized to change a lease')).toBe(
      'You do not have permission to change this agreement.',
    );
  });

  it('tells an owner that generation is already running, rather than a reference', () => {
    /*
     * 20260808000100 made generate_rent_dues take an advisory lock and raise
     * rather than queue behind the nightly run. Unmapped, that message would
     * reach the screen as "Something went wrong (ref …)", which is exactly the
     * wrong thing to tell somebody whose only problem is that it is already
     * being done.
     */
    const raised = 'generate_rent_dues: a run is already in progress';
    expect(friendlyDbError(raised)).toContain('already being raised');
    expect(friendlyDbError(raised)).not.toMatch(/ref [0-9a-f]{4}/);
    expect(friendlyDbError(raised)).not.toContain('generate_rent_dues');
  });

  it('exposes the mapping separately, so a caller with its own generic wording can still use it', () => {
    /*
     * This is the test that was missing, and its absence is why a dead path
     * shipped. The advisory-lock message HAD a mapping and HAD a passing test —
     * but the only screen that raises it built its own sentence for every
     * failure and never called the mapper, so no user could ever have seen it.
     * Testing friendlyDbError in isolation could not catch that; asserting the
     * contract callers actually compose against can.
     */
    const running = 'generate_rent_dues: a run is already in progress';
    expect(mapDbError(running)).toContain('already being raised');
    expect(mapDbError(running)).toBe(friendlyDbError(running));

    // Null, not a guess, for anything unrecognised — which is what lets a caller
    // fall back to wording that names its own operation.
    expect(mapDbError('function public.some_internal_helper(uuid) does not exist')).toBeNull();
    expect(mapDbError('')).toBeNull();
    expect(mapDbError(null)).toBeNull();

    // And friendlyDbError stays exactly "the mapping, or the generic one".
    const unmapped = 'some entirely unforeseen postgres failure';
    expect(mapDbError(unmapped)).toBeNull();
    expect(friendlyDbError(unmapped)).toMatch(/^Something went wrong\. Please try again\. \(ref [0-9a-f]{4}\)$/);
  });

  it('never puts schema detail on the screen', () => {
    const raw =
      'null value in column "due_day" of relation "leases" violates not-null constraint';
    const shown = friendlyDbError(raw);
    expect(shown).not.toContain('due_day');
    expect(shown).not.toContain('relation');

    const unmapped = 'function public.some_internal_helper(uuid) does not exist';
    const out = friendlyDbError(unmapped);
    expect(out).not.toContain('some_internal_helper');
    expect(out).not.toContain('public.');
    expect(out).toMatch(/\(ref [0-9a-f]{4}\)$/);
  });

  it('gives the same reference for the same failure', () => {
    const a = friendlyDbError('some unmapped thing');
    const b = friendlyDbError('some unmapped thing');
    const c = friendlyDbError('a different unmapped thing');
    expect(a).toBe(b);
    expect(a).not.toBe(c);
  });

  it('has something to say when there is no message at all', () => {
    expect(friendlyDbError(null)).toBe('Something went wrong. Please try again.');
    expect(friendlyDbError(undefined)).toBe('Something went wrong. Please try again.');
  });
});
