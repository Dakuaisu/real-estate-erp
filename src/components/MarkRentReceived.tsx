'use client';

import { useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { useCanTickRent } from '@/components/AppShell';
import { Button } from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatMonthLong, formatPeriod } from '@/lib/format';
import { keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';

/**
 * Tick a rent month as received, from wherever the chasing is happening.
 *
 * The tick already existed on the lease page (RentRemindersPanel), but that is
 * the wrong place for the common case: the office works down the follow-up list,
 * and "they've paid" was costing a navigation into the agreement, a scroll to
 * the rent panel, a click, and a navigation back — for the single most frequent
 * action in the whole app. This puts it where the tenant's name already is.
 *
 * WHICH MONTH IT TICKS. The oldest outstanding one, always, and it says so on
 * the button whenever there is more than one. Rent arriving against the oldest
 * unpaid month is the same convention the money side already follows — FIFO,
 * oldest first — so the two halves of a tenant's account cannot tell different
 * stories about which month is settled.
 *
 * A tenant three months behind therefore needs three clicks. That is deliberate:
 * a "mark all received" control would make three months disappear on one
 * mis-click, and the undo for that is owner-only and one month at a time.
 *
 * WHY THE BUTTON STAYS DISABLED UNTIL THE LIST HAS REFRESHED. This control does
 * not target a fixed row — it targets "whichever month is oldest right now",
 * read from the follow-up query's cache. Releasing it the moment the write
 * returns would leave it enabled for the several hundred milliseconds the
 * refetch takes, still labelled with the month just ticked, and a second click
 * in that window would re-send the settled month, match nothing, and report
 * success. Somebody clicking three times for a tenant three months behind would
 * settle one month and believe they had settled three. So `busy` is held until
 * the cache that decides the next target has actually caught up.
 *
 * WHY THE WRITE ASKS FOR ITS ROWS BACK. A refused tick is not an error. RLS
 * denies by filtering rows away, so PostgREST answers 204 and supabase-js
 * resolves with `error: null` whether one row changed or none. Without
 * `.select()` this component could not tell a successful tick from a silent
 * refusal, and would clear the list and move on in both cases. Worse, in the
 * two-manager case lib/query.ts explicitly designs for, a month somebody else
 * had already ticked would report success, the label would advance to the NEXT
 * month, and a second click would tick a month nobody had paid — which only the
 * owner can undo.
 *
 * WHAT IT DOES NOT DO. There is no amount here, because this system does not
 * hold one. A part payment is recorded as a note on the lease page's rent panel,
 * which is the only place with room to write down what actually arrived.
 */
export function MarkRentReceived({
  leaseId,
  months,
  full = false,
  size,
  variant = 'secondary',
  onDone,
}: {
  leaseId: string;
  /** Unpaid, already-due rent months for this lease, oldest first. */
  months: string[] | null | undefined;
  full?: boolean;
  size?: 'sm';
  variant?: 'primary' | 'secondary' | 'ghost';
  /**
   * Called with the month that was settled, so the page can announce it. The row
   * itself often disappears at that moment — the announcement has to live
   * somewhere that survives it.
   */
  onDone?: (periodStart: string) => void;
}) {
  const canTick = useCanTickRent();
  const queryClient = useQueryClient();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * Which agreement this instance is currently showing. Call sites should key
   * this component by lease, and both of ours do — but the chase screen swaps
   * tenants through a fixed slot, and if that key were ever dropped a reused
   * instance would apply one tenant's outcome to the next one's name. Checking
   * the ref before every setState after an await makes the component safe
   * wherever it is mounted rather than only where it is keyed.
   */
  const liveLease = useRef(leaseId);
  useEffect(() => {
    liveLease.current = leaseId;
    setBusy(false);
    setError(null);
  }, [leaseId]);

  const oldest = months?.[0];

  /*
   * Nothing to tick, or not this person's to tick. Rendering nothing rather than
   * a disabled control: a greyed-out button on every row of a list invites the
   * reader to work out why, and the answer is never interesting.
   */
  if (!canTick || !oldest) return null;

  const laterMonths = (months?.length ?? 1) - 1;

  async function markReceived(targetLease: string, targetMonth: string) {
    setError(null);
    setBusy(true);

    const supabase = createClient();

    /*
     * settled_by is not sent. enforce_rent_period_scope() stamps it from
     * auth.uid() on the way in, so the tick is filed under whoever clicked it
     * whatever this client claims — which is the entire evidentiary value of a
     * tick, and it is thin enough already.
     *
     * `.is('settled_at', null)` makes this idempotent: a month somebody has
     * already settled matches nothing rather than having its timestamp
     * overwritten, so the record keeps saying when the money was first reported.
     */
    const { data: updated, error: writeError } = await supabase
      .from('rent_periods')
      .update({ settled_at: new Date().toISOString() })
      .eq('lease_id', targetLease)
      .eq('period_start', targetMonth)
      .is('settled_at', null)
      .select('id');

    if (liveLease.current !== targetLease) return;

    if (writeError) {
      setBusy(false);
      setError(friendlyDbError(writeError.message));
      return;
    }

    if (!updated || updated.length === 0) {
      /*
       * Nothing changed, and the database will not say why — so ask. One extra
       * read, only on the path that has already gone wrong, to tell "somebody
       * beat you to it" apart from "you are not allowed to do this". Both look
       * identical over the wire and mean very different things to the person
       * holding the phone.
       */
      const { data: current } = await supabase
        .from('rent_periods')
        .select('settled_at')
        .eq('lease_id', targetLease)
        .eq('period_start', targetMonth)
        .maybeSingle();

      if (liveLease.current !== targetLease) return;

      setBusy(false);
      setError(
        current == null
          ? 'This agreement is no longer visible to you. Ask the owner to check which properties you are assigned to.'
          : current.settled_at != null
            ? `${formatMonthLong(targetMonth)} had already been marked received by somebody else.`
            : `${formatMonthLong(targetMonth)} could not be saved. You may not have permission to change this agreement.`,
      );

      // The screen is out of date whichever of those it was.
      void queryClient.invalidateQueries({ queryKey: keys.followUp });
      void queryClient.invalidateQueries({ queryKey: keys.lease(targetLease) });
      return;
    }

    /*
     * The same four keys every money write in this app invalidates, and for the
     * same reason — a rent tick is visible in all of them:
     *
     *   followUp   this list, and the chase screen, which share the key.
     *   lease(id)  a prefix of keys.rentPeriods(), so one call covers the lease
     *              page's rent panel and its balance.
     *   tenants    a PREFIX of keys.tenant(id): the tenant page carries its own
     *              unpaid_rent_months from get_tenant_page, and without this it
     *              would keep showing a month as owed — and keep offering to
     *              WhatsApp the tenant about it — after it had been ticked.
     *   properties the property month sheet's rent_received column is this same
     *              fact, printed.
     *
     * The first two are awaited because this button's next target is read from
     * them; the other two are fire-and-forget because nothing here depends on
     * them and invalidate only refetches what is currently mounted anyway.
     */
    await Promise.all([
      queryClient.invalidateQueries({ queryKey: keys.followUp }),
      queryClient.invalidateQueries({ queryKey: keys.lease(targetLease) }),
    ]);
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    void queryClient.invalidateQueries({ queryKey: keys.properties });

    onDone?.(targetMonth);

    if (liveLease.current !== targetLease) return;
    setBusy(false);
  }

  const label = laterMonths > 0 ? `Rent received · ${formatPeriod(oldest)}` : 'Rent received';

  const remainder =
    laterMonths === 0
      ? ''
      : laterMonths === 1
        ? ' One later month stays outstanding.'
        : ` ${laterMonths} later months stay outstanding.`;

  /** Appended to the visible label for screen readers: which month, and what is left. */
  const detail = `${formatMonthLong(oldest)}.${remainder}`;

  /** The mouse tooltip, phrased as the action rather than a fragment. */
  const title = `Mark ${formatMonthLong(oldest)} rent as received.${remainder}`;

  const target = oldest;

  return (
    <span className={full ? 'block' : 'inline-block'}>
      {/*
        The month is appended as sr-only text INSIDE the button rather than set
        as an aria-label. An aria-label would replace the visible words entirely,
        and a voice-control user saying "rent received" — which is what they can
        see — would then match nothing. Appending keeps the accessible name
        starting with the visible text and still tells a screen reader exactly
        which month is about to be ticked, which is the one thing that is
        genuinely ambiguous here.
      */}
      <Button
        type="button"
        variant={variant}
        size={size}
        full={full}
        disabled={busy}
        title={title}
        onClick={() => void markReceived(leaseId, target)}
      >
        {busy ? 'Saving…' : label}
        {busy ? null : <span className="sr-only"> — {detail}</span>}
      </Button>
      {error ? (
        <span className="mt-1 block text-xs text-critical" role="alert">
          {error}
        </span>
      ) : null}
    </span>
  );
}

/**
 * The confirmation that a month was ticked, kept somewhere that outlives the row.
 *
 * Ticking the last thing a tenant owed takes them off the follow-up list, which
 * means the control that would have reported success has just unmounted. A
 * screen reader is told nothing at all and focus falls to the body. This is a
 * live region owned by the page rather than the row, so the announcement
 * survives the row leaving.
 *
 * Visible as well as announced: the sighted equivalent of the same problem is a
 * row silently vanishing, which reads as easily as "did that work?" as it does
 * as "done".
 */
export function RentTickAnnouncement({ month }: { month: string | null }) {
  return (
    <p
      role="status"
      aria-live="polite"
      className={
        month
          ? 'mb-3 rounded-control border border-line bg-sunken px-3 py-2 text-sm text-ink-muted'
          : 'sr-only'
      }
    >
      {month ? `${formatMonthLong(month)} rent marked received.` : ''}
    </p>
  );
}
