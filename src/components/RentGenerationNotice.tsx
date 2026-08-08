'use client';

import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { useIsOwnerAdmin } from '@/components/AppShell';
import { runRentGeneration } from '@/app/(app)/rent-generation-actions';
import { Button, ErrorNote, SuccessNote } from '@/components/ui';
import { formatPeriod } from '@/lib/format';
import { STALE, keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';

/**
 * The health check, shared.
 *
 * The home page calls this too, and holds its own first paint until it has
 * answered. That is the fix for what used to be the app's largest layout shift:
 * this component drew nothing while the RPC was in flight and then injected a
 * banner ABOVE the follow-up list, shoving the whole page down a moment after it
 * had settled — on the first screen anybody sees.
 *
 * Reserving space instead would have been worse: the healthy case is the common
 * one, so every user would get a hole that collapsed rather than the unlucky few
 * getting a banner that appeared. Waiting is cheap here and only for owners:
 * measured on the bench portfolio, this is 4.6 ms against 55 ms for the
 * follow-up list it sits above, so the answer is already there in practice.
 *
 * Same key from lib/query.ts in both places, so TanStack serves one request.
 */
export function useRentGenerationHealth() {
  const isOwnerAdmin = useIsOwnerAdmin();
  return useQuery({
    queryKey: keys.rentGenerationHealth,
    enabled: isOwnerAdmin,
    // Not on every focus: this is a background fact about the schedule, not
    // something that changes while somebody is looking at it.
    staleTime: STALE.masterData,
    queryFn: () => rpc<RentGenerationHealth | null>('rent_generation_health'),
  });
}

/**
 * "Rent has not been raised for everybody."
 *
 * The failure this exists for is silent by construction. Rent generation used
 * to bill only on the exact due day, so one missed night meant that month was
 * never owed by anybody — and the follow-up list below simply showed fewer
 * people in arrears, which reads as good news. Worse, 20260730000500 installs
 * the pg_cron jobs only if the extension happens to be enabled, and merely
 * raises a NOTICE otherwise: `supabase db push` reports success, no job is
 * scheduled, and no screen says so.
 *
 * That tolerance in the migration has to stay — the local harness and
 * `supabase db reset` have no pg_cron, and a migration that aborted there would
 * be a worse bug than the one it guards. So the answer is not to make the
 * migration fail. It is to put the fact on the screen the owner opens first.
 *
 * The number shown is not "is a cron job scheduled". It is how many live
 * agreements have a rent period whose due date has passed and which was never
 * raised — which is true whether the job is missing, disabled, erroring, or
 * scheduled and quietly failing, and is the only version of the question an
 * owner can act on.
 *
 * Owner only. rent_generation_health() returns null to anyone else, so a manager
 * or accountant renders nothing at all here.
 */
export function RentGenerationNotice() {
  const isOwnerAdmin = useIsOwnerAdmin();
  const queryClient = useQueryClient();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState<string | null>(null);

  const { data } = useRentGenerationHealth();

  if (!isOwnerAdmin || !data) return null;

  const unbilled = Number(data.unbilled_periods ?? 0);
  /*
   * NOT gated on pg_cron_available.
   *
   * It was, and that made this banner unreachable in the one state it matters
   * most: on a fresh Supabase project pg_cron is off, so pg_cron_available is
   * false, scheduleMissing was false, and the early return below hid the notice
   * entirely — including the paragraph further down that exists to say "the
   * pg_cron extension is not enabled on this project". It only appeared once
   * unbilled_periods rose above zero, which is to say after the first tenant had
   * already gone unbilled past their due day.
   *
   * A job that is not scheduled is not scheduled, whatever the reason. The
   * wording below already distinguishes the two cases.
   */
  const scheduleMissing = !data.generation_scheduled;

  // Nothing wrong, nothing to say. The common case draws no chrome at all.
  if (unbilled === 0 && !scheduleMissing) return null;

  async function generate() {
    setBusy(true);
    setError(null);
    setDone(null);

    const result = await runRentGeneration();
    setBusy(false);

    if (!result.ok) {
      setError(result.error);
      return;
    }

    setDone(
      result.created === 0
        ? 'Nothing was left to raise.'
        : `Raised ${result.created} rent ${result.created === 1 ? 'period' : 'periods'}.`,
    );
    void queryClient.invalidateQueries({ queryKey: keys.rentGenerationHealth });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });

    /*
     * And every lease branch, because this raises rent across the whole
     * portfolio and cannot name the leases it touched.
     *
     * The breakdown on this very screen is the reason. It caches under
     * ['lease', id, 'balance'] — a different root from all three keys above, so
     * nothing invalidated it, and nothing else could: this notice only ever
     * renders on the home page, where no lease screen is mounted to do it. An
     * open breakdown is an ACTIVE query, so with no invalidation TanStack has no
     * trigger to refetch at all; it does not go stale after thirty seconds, it
     * simply stays wrong. The row above it would show the new total while the
     * ledger under it still listed the old months and printed an old total of
     * its own — on the panel that exists so staff can explain the figure to the
     * tenant standing in front of them.
     *
     * keys.properties for the same reason as the lease page: the per-unit "Owed"
     * column on every property is a rent_dues sum, and this just raised rent.
     */
    void queryClient.invalidateQueries({ queryKey: keys.leasesAll });
    void queryClient.invalidateQueries({ queryKey: keys.properties });
  }

  return (
    <div
      role="status"
      className="mb-5 rounded-panel border border-critical-line bg-critical-soft px-5 py-4"
    >
      <p className="font-semibold text-critical">
        {unbilled > 0
          ? `Rent has not been raised on ${unbilled} ${unbilled === 1 ? 'agreement' : 'agreements'}`
          : 'The nightly rent job is not scheduled'}
      </p>

      <div className="mt-1.5 space-y-1.5 text-sm text-critical">
        {unbilled > 0 ? (
          <p>
            {unbilled === 1 ? 'It is' : 'They are'} past the due day and no rent period exists
            {data.oldest_unbilled_month
              ? `, the earliest for ${formatPeriod(data.oldest_unbilled_month)}`
              : ''}
            . Until this is put right {unbilled === 1 ? 'that tenant' : 'those tenants'} will not
            appear on the follow-up list below, and nobody will be chased for that month.
          </p>
        ) : null}

        {!data.pg_cron_available ? (
          <p>
            The pg_cron extension is not enabled on this project, so the nightly job could not be
            installed. Enable it under Database → Extensions, then re-run the migration that
            schedules the jobs.
          </p>
        ) : scheduleMissing ? (
          <p>
            pg_cron is enabled but no rent job is scheduled, so nothing will be raised tomorrow
            either. Re-run the migration that schedules it.
          </p>
        ) : null}
      </div>

      {error ? (
        <div className="mt-3">
          <ErrorNote>{error}</ErrorNote>
        </div>
      ) : null}
      {done ? (
        <div className="mt-3">
          <SuccessNote>{done}</SuccessNote>
        </div>
      ) : null}

      {unbilled > 0 ? (
        <div className="mt-3">
          <Button size="sm" disabled={busy} onClick={() => void generate()}>
            {busy ? 'Raising rent…' : 'Raise it now'}
          </Button>
        </div>
      ) : null}
    </div>
  );
}

type RentGenerationHealth = {
  as_of: string;
  pg_cron_available: boolean;
  scheduled_jobs: string[];
  generation_scheduled: boolean;
  unbilled_periods: number;
  oldest_unbilled_month: string | null;
};
