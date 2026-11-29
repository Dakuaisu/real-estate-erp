/**
 * Turns Postgres / PostgREST error text into something a non-technical field
 * user can act on (Build Spec Section 10).
 *
 * Note the RLS case: because authorization lives entirely in the database, a
 * user who tries something they are not allowed to do gets a policy violation
 * back rather than a pre-emptive client-side block. That is the intended
 * behaviour — this function only makes the message readable.
 *
 * Anything not recognised here is replaced with a generic sentence rather than
 * passed through. Raw database text names tables, columns, constraints and
 * functions — a free schema map for anyone probing PostgREST with a staff
 * login, and unreadable to the person it is shown to. The detail is not lost:
 * server-side callers put it in the log through `logUnmapped`, and the user
 * gets a short reference that matches the log line.
 */

const GENERIC = 'Something went wrong. Please try again.';

/**
 * The mapping on its own: a sentence, or null when nothing here recognises the
 * message.
 *
 * Split out from friendlyDbError because a caller that has its own framing for
 * the generic case needs to know which it got. rent-generation-actions.ts is
 * the reason: it built its own "Rent generation could not run. Please try again.
 * (ref …)" for every failure, which meant the mapping for
 * 'a run is already in progress' — added in the same commit as the advisory lock
 * it exists to explain, with a passing test — was never reached from the one
 * screen that raises it. The test passed because it called this function
 * directly. The path was dead.
 *
 * `friendlyDriveError` in lib/drive.ts has always had this shape, and the upload
 * route has always used it correctly. This makes the database side match.
 */
export function mapDbError(message: string | null | undefined): string | null {
  if (!message) return null;
  const m = message.toLowerCase();

  /*
   * The request never reached the database — no connection, DNS, a dropped
   * mobile signal. The browser's own wording for this is "TypeError: Failed to
   * fetch", which had been going straight to the screen.
   */
  if (m.includes('failed to fetch') || m.includes('networkerror') || m.includes('load failed')) {
    return 'Could not reach the server. Check your connection and try again.';
  }
  if (m.includes('row-level security') || m.includes('permission denied')) {
    return 'You do not have permission to do that.';
  }

  /*
   * The messages the lease column-scope trigger actually raises.
   *
   * The branch these replace matched 'only change the expected payment date',
   * which was the wording before 20260730000700 rewrote that trigger. It had
   * been dead for four migrations while both live messages fell through to the
   * raw passthrough — and it described a permission model the database no
   * longer enforces, which is worse than saying nothing.
   */
  if (m.includes('cannot be re-identified')) {
    return 'A lease cannot be moved to a different unit or tenant. End it and create a new one.';
  }
  if (m.includes('not authorized to change a lease')) {
    return 'You do not have permission to change this agreement.';
  }
  if (m.includes('cannot be re-pointed at another file')) {
    return 'A document cannot be moved to another record. Delete it and upload it again.';
  }
  if (m.includes('choose the date the renewed agreement starts')) {
    return 'Choose the date the renewed agreement starts.';
  }
  if (m.includes('already been renewed')) {
    return 'This agreement has already been renewed. Open the replacement agreement instead.';
  }
  if (m.includes('set by renewing it')) {
    return 'Whether an agreement has been renewed is set by renewing it, not by hand.';
  }
  if (m.includes('only the owner can undo a rent tick')) {
    return 'Only the owner can undo a rent tick.';
  }
  if (m.includes('a rent tick cannot be re-dated or re-assigned')) {
    return 'A rent tick cannot be re-dated or re-assigned. Ask the owner to undo it.';
  }

  /*
   * "Raise it now" pressed while the nightly job is mid-run. 20260808000100 made
   * generation take an advisory lock and refuse rather than queue, because
   * queueing meant blocking row by row on the other run's uncommitted inserts —
   * a spinner for as long as the whole nightly pass, with nothing on screen to
   * explain it. Saying so is the point of the lock.
   */
  if (m.includes('a run is already in progress')) {
    return 'Rent is already being raised right now. Give it a minute, then refresh this page.';
  }

  if (m.includes('rent_periods_lease_period_uk') || m.includes('rent_dues_lease_period_uk') || (m.includes('duplicate key') && m.includes('rent_dues'))) {
    return 'A rent period for that month already exists on this lease.';
  }
  if (m.includes('electricity_readings_lease_period_uk')) {
    return 'A meter reading already exists for that month. Choose a different month or correct the recorded reading.';
  }
  if (m.includes('leases_expected_date_horizon_chk')) {
    return 'Choose an expected payment date within the next two years.';
  }
  // The database allows one active agreement per unit. The unit dropdown does
  // not filter out occupied units, so this is the message that explains it.
  if (m.includes('leases_one_active_per_unit')) {
    return 'That unit already has an active agreement. End the current one, or renew it, before starting another.';
  }
  /*
   * Three constraints the forms can reach that had no message, so a real,
   * fixable mistake arrived as "Something went wrong (ref …)". The sibling
   * units_property_label_uk below was mapped, which is what makes these read as
   * an oversight rather than a decision.
   *
   * The two blank-name ones are reachable because an HTML `required` attribute
   * is satisfied by a space: the field looks filled, .trim() sends '', and the
   * table refuses it.
   */
  if (m.includes('units_label_not_blank')) {
    return 'Give the unit a name — a space is not a name.';
  }
  if (m.includes('lease_parties_name_not_blank')) {
    return 'Enter their full name — a space is not a name.';
  }
  if (m.includes('lease_charges_lease_name_uk')) {
    // "Correct amount" on the existing row is the control this points at. It was
    // a dead end until 10 August — the panel had no update control at all, so a
    // user who followed this advice found nothing to follow it with, and a
    // property manager could not even take the other branch, since Remove is
    // owner-only.
    return 'This agreement already has a charge with that name. Use “Correct amount” on the existing one, or give this one a different name.';
  }
  if (m.includes('units_property_label_uk')) {
    return 'That unit name is already used in this property. Give it a different one.';
  }
  /*
   * The duplicate-payment guards from 20260808000200. The client's busy flag
   * cannot catch the case these exist for — a request that timed out after the
   * server committed and was retried — so the person seeing this message did
   * nothing wrong and their payment is already recorded.
   */
  if (m.includes('payments_no_same_day_duplicate')) {
    return 'That exact payment is already recorded for today — same amount, same method. Check the payment history before entering it again; if this really is a second payment, change the method or the date.';
  }
  if (m.includes('deposit_entries_no_same_day_duplicate')) {
    return 'That exact deposit movement is already recorded for today. Check the deposit history before entering it again.';
  }

  if (m.includes('expected_payment_history_lease_date_uk')) {
    return 'That expected payment date has already been recorded for this agreement.';
  }
  if (m.includes('rent_dues_charge_month_chk')) {
    return 'A charge belongs to a whole month. Choose the month rather than a date within it.';
  }
  if (m.includes('rent_dues_charge_label_chk')) {
    return 'Give the charge a name, so it can be explained on a bill.';
  }
  if (m.includes('tenants_phone_e164_chk')) {
    return 'Enter the mobile number with country code, for example +919876543210.';
  }
  if (m.includes('lease_parties_phone_chk')) {
    return 'Enter their phone number with a country code, for example +919876543210, or leave it blank.';
  }
  if (m.includes('payments_amount_check')) {
    return 'Enter an amount greater than zero.';
  }
  /*
   * These two compare against the Indian calendar date since 20260804000500.
   * Neither was mapped before, so a receipt entered late in the evening — when
   * a UTC database still thinks it is yesterday — produced raw Postgres text.
   */
  if (m.includes('payments_paid_date_not_future')) {
    return 'A payment cannot be dated in the future. Check the date.';
  }
  if (m.includes('deposit_entries_not_future_chk')) {
    return 'A deposit movement cannot be dated in the future. Check the date.';
  }
  if (m.includes('deposit_entries_reason_chk')) {
    return 'A deduction needs a reason, so the tenant can be told what it was for.';
  }
  if (m.includes('leases_due_day_check')) {
    return 'The rent due day must be between 1 and 31.';
  }
  if (m.includes('leases_term_chk')) {
    return 'The agreement cannot end before it starts. Check the dates.';
  }
  if (m.includes('violates not-null constraint')) {
    return 'Something needed was left blank. Check the fields and try again.';
  }
  if (m.includes('violates foreign key')) {
    return 'That record is linked to something else and cannot be changed here.';
  }
  if (m.includes('already registered') || m.includes('already been registered')) {
    return 'An account with those details already exists.';
  }

  return null;
}

/**
 * The mapped sentence if there is one, otherwise a generic one with a reference.
 *
 * This is what almost every caller wants, and its behaviour is unchanged. Note
 * that it is NOT idempotent — mapping a mapped message destroys it, because the
 * result matches none of the branches above and falls through to the generic
 * case. Twenty-two of the twenty-three sentences this can return do that. The
 * five screens that used to call it on a message lib/rpc.ts had already mapped
 * were showing "Something went wrong (ref …)" where the user should have been
 * told to check their connection. There is a test for that.
 */
export function friendlyDbError(message: string | null | undefined): string {
  if (!message) return GENERIC;
  return mapDbError(message) ?? `${GENERIC} (ref ${errorReference(message)})`;
}

/**
 * A short, stable fingerprint of a message.
 *
 * Deliberately not random: the same failure produces the same reference every
 * time, so two people reporting "ref 4f2a" are reporting the same thing. It is
 * derived from the text rather than stored anywhere, and it discloses nothing —
 * four hex digits do not lead back to the message.
 */
export function errorReference(message: string): string {
  let h = 0;
  for (let i = 0; i < message.length; i++) {
    h = (h * 31 + message.charCodeAt(i)) | 0;
  }
  return (h >>> 0).toString(16).padStart(8, '0').slice(0, 4);
}

/**
 * Records an unmapped failure where an operator can read it, and returns the
 * reference the user will quote.
 *
 * Server-side callers only — route handlers and server actions — because the
 * server log is the one place the detail is allowed to exist.
 */
export function logUnmapped(context: string, message: string | null | undefined): string {
  const text = message ?? 'unknown';
  const ref = errorReference(text);
  console.error(`[${context}] ref ${ref}: ${text}`);
  return ref;
}
