'use server';

import { friendlyDbError, logUnmapped, mapDbError } from '@/lib/errors';
import { createAdminClient } from '@/lib/supabase/admin';
import { createServerSupabase } from '@/lib/supabase/server';

/**
 * Running rent generation by hand.
 *
 * The nightly pg_cron job is the normal path and nothing here replaces it. This
 * exists because there was NO way back from a night the job did not run: before
 * 20260804000100, generation billed only on the exact due day, EXECUTE was
 * revoked from both `authenticated` and `service_role`, and the only recovery
 * was database-owner access to the SQL editor or re-entering every affected
 * month by hand through "Add an earlier rent period".
 *
 * Generation now catches up on its own, so a missed night heals at the next run.
 * What this covers is the case that catch-up cannot reach on its own: a job that
 * was never installed, or was down for longer than the look-back window.
 *
 * It is a Server Action rather than an RPC because it needs SUPABASE_SECRET_KEY,
 * and the secret key bypasses RLS — which is exactly why requireOwnerAdmin()
 * runs first, reading the CALLER's own profile through the CALLER's own session
 * before any privileged client is created. Same shape as the staff actions.
 */

type Result = { ok: true; created: number } | { ok: false; error: string };

async function requireOwnerAdmin() {
  const supabase = await createServerSupabase();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) return { ok: false as const, error: 'Please sign in again.' };

  /*
   * my_role(), not profiles.role — see the same note in users/actions.ts.
   * Revocation does not touch the role column, so reading it let a revoked owner
   * through. It matters more here than anywhere: what this guard protects is a
   * call made with the SERVICE-ROLE key, which bypasses RLS entirely, and
   * generate_rent_dues skips its own owner check for service_role because
   * request_is_end_user() is false. This function is the only thing standing in
   * front of a portfolio-wide write.
   */
  const { data: role, error } = await supabase.rpc('my_role');

  // Fail closed: a read that did not answer is not permission granted.
  if (error) return { ok: false as const, error: friendlyDbError(error.message) };
  if (role !== 'owner_admin') {
    return { ok: false as const, error: 'Only the owner can run rent generation.' };
  }
  return { ok: true as const };
}

/**
 * @param fromMonth `yyyy-mm`, optional. Given, it overrides the safety rule that
 *   generation never reaches behind an agreement's first billed month — which is
 *   the rule that stops a portfolio loaded mid-tenancy being double-billed, and
 *   which only a person should be able to set aside.
 */
export async function runRentGeneration(fromMonth?: string): Promise<Result> {
  const guard = await requireOwnerAdmin();
  if (!guard.ok) return guard;

  let from: string | null = null;
  if (fromMonth) {
    if (!/^\d{4}-\d{2}$/.test(fromMonth)) {
      return { ok: false, error: 'Choose the month to generate from.' };
    }
    from = `${fromMonth}-01`;
  }

  const { data, error } = await createAdminClient().rpc('generate_rent_dues', {
    p_as_of: indianToday(),
    p_catch_up_months: 3,
    p_from: from,
  });

  if (error) {
    /*
     * Mapped first, and the detail logged either way.
     *
     * This used to return its own sentence for every failure, so the one message
     * this screen is most likely to produce never reached it. Generation takes an
     * advisory lock (20260808000100) and refuses rather than queueing behind the
     * nightly run — and the whole point of refusing instead of waiting is to be
     * able to SAY so. Told "Rent generation could not run. Please try again", an
     * owner does exactly what the lock exists to prevent: presses it again.
     *
     * The generic wording is kept for anything unrecognised, because naming which
     * operation failed is worth more than "something went wrong" on a screen with
     * a button on it. errorReference() is deterministic on the message, so the
     * reference the user quotes matches the log line either way.
     */
    const mapped = mapDbError(error.message);
    const ref = logUnmapped('rent-generation/run', error.message);
    return {
      ok: false,
      error: mapped ?? `Rent generation could not run. Please try again. (ref ${ref})`,
    };
  }

  return { ok: true, created: Number(data ?? 0) };
}

/**
 * Today in India, not on the server.
 *
 * Vercel runs in UTC, so between 00:00 and 05:30 IST the server's own date is
 * still yesterday — which would tell generation that a rent period due today has
 * not come due yet. The nightly cron job passes the same thing explicitly for
 * the same reason.
 */
function indianToday(): string {
  return new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Kolkata',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(new Date());
}
