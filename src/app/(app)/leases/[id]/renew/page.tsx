'use client';

import { useParams, useRouter } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import {
  Button,
  Checkbox,
  EmptyState,
  ErrorNote,
  ErrorState,
  Field,
  Fieldset,
  FormActions,
  InfoNote,
  PageHeader,
  Panel,
  TextInput,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { dayAfter, formatDate, formatMoney, oneYearLess, parsePositiveMoney, previousDay } from '@/lib/format';
import { keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';

type LeaseForRenewal = {
  id: string;
  rent_amount: number;
  due_day: number;
  start_date: string | null;
  end_date: string | null;
  status: 'active' | 'ended';
  renewal_status: string;
  tenants: { name: string } | null;
  units: { label: string; properties: { id: string; name: string } | null } | null;
};


/**
 * Renew an agreement.
 *
 * This creates a NEW agreement and closes the old one; it does not edit the old
 * one into a new shape. That is the whole reason the history stays true — the
 * rent periods, payments, meter readings and deposit entries of the previous
 * term keep pointing at the term they happened in, and outstanding arrears stay
 * against the agreement that incurred them rather than appearing as debt under a
 * term that had not begun.
 *
 * All three writes go through one database function so a failure part-way cannot
 * leave the unit with two live agreements, or none.
 */
export default function RenewLeasePage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const leaseId = params.id;
  const queryClient = useQueryClient();

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * Under the lease's key, so this participates in the cache like everything
   * else: coming back to this form is instant, and anything that invalidates
   * keys.lease(id) — a payment, an edit, the renewal itself — refetches it
   * rather than leaving last term's rent and end date on screen. Its own
   * sub-key because the column list here is not the one get_lease_page returns;
   * the prefix is what matters for invalidation.
   */
  const {
    data: lease,
    error: loadError,
    isPending,
    refetch: reloadLease,
  } = useQuery({
    queryKey: [...keys.lease(leaseId), 'renew-context'],
    queryFn: async (): Promise<LeaseForRenewal> => {
      const { data, error: readError } = await createClient()
        .from('leases')
        .select(
          'id, rent_amount, due_day, start_date, end_date, status, renewal_status, tenants(name), units(label, properties(id, name))',
        )
        .eq('id', leaseId)
        .maybeSingle();

      // A read that failed is a different fact from an agreement that does not
      // exist, and telling a manager the second when the first happened is what
      // makes RLS look broken. The sentinel below keeps them apart. See the
      // same note in log-payment/page.tsx.
      if (readError) throw new Error(friendlyDbError(readError.message));
      if (!data) throw new Error('missing');
      return data as LeaseForRenewal;
    },
  });
  const missing = loadError?.message === 'missing';

  /*
   * Null until somebody types something, then their answer. The row is never
   * copied into state: an effect doing that would be a second source of truth
   * for the rent and the term, and it would quietly discard whatever a refetch
   * brought back.
   */
  const [pickedStart, setPickedStart] = useState<string | null>(null);
  const [pickedEnd, setPickedEnd] = useState<string | null>(null);
  const [pickedRent, setPickedRent] = useState<string | null>(null);
  const [pickedDueDay, setPickedDueDay] = useState<string | null>(null);
  const [copyCharges, setCopyCharges] = useState(true);
  const [copyParties, setCopyParties] = useState(true);

  // The new term starts the day after the old one ends, which is what a renewal
  // means and saves the most common piece of date arithmetic.
  const suggestedStart = lease?.end_date ? dayAfter(lease.end_date) : '';
  const startDate = pickedStart ?? suggestedStart;
  const endDate = pickedEnd ?? (suggestedStart ? oneYearLess(suggestedStart) : '');
  const rent = pickedRent ?? (lease ? String(lease.rent_amount) : '');
  const dueDay = pickedDueDay ?? (lease ? String(lease.due_day) : '');

  const unitPropertyId = lease?.units?.properties?.id;

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);

    /*
     * Parsed, not Number()'d, and refused rather than sent.
     *
     * These are type="text" fields on purpose — a numeric keypad beats a spinner
     * on a phone — so people type 55,000 and ₹55000, both of which Number()
     * turns into NaN. JSON.stringify then sends NaN as null, and renew_lease
     * does coalesce(p_rent_amount, old_lease.rent_amount). The renewal
     * SUCCEEDED, showed no error, and quietly carried last year's rent into the
     * new agreement.
     *
     * It hid itself, too: the live increase summary further down computed
     * Number(rent) the same way, so Number.isFinite(increase) was false and the
     * one thing on screen that would have shown the mistake disappeared in
     * exactly the case where it mattered.
     *
     * Blank still means "keep the same rent" — that is what null is for. What
     * is refused is text that cannot be read as money, because guessing which
     * of those two a user meant is how the bug happened in the first place.
     */
    const parsedRent = rent.trim() === '' ? null : parsePositiveMoney(rent);
    if (rent.trim() !== '' && parsedRent == null) {
      setError('Enter the new rent as a number, or leave it blank to keep the current rent.');
      return;
    }

    const parsedDueDay = dueDay.trim() === '' ? null : Number(dueDay.trim());
    if (parsedDueDay != null && (!Number.isInteger(parsedDueDay) || parsedDueDay < 1 || parsedDueDay > 31)) {
      setError('The rent due day must be a whole number between 1 and 31.');
      return;
    }

    setBusy(true);

    const { data, error: rpcError } = await createClient().rpc('renew_lease', {
      p_lease_id: leaseId,
      p_start_date: startDate,
      p_end_date: endDate || null,
      p_rent_amount: parsedRent,
      p_due_day: parsedDueDay,
      p_copy_charges: copyCharges,
      p_copy_parties: copyParties,
    });

    setBusy(false);
    if (rpcError || !data) {
      setError(friendlyDbError(rpcError?.message));
      return;
    }
    /*
     * A renewal closes one agreement and opens another, so name what it touched
     * rather than clearing the cache wholesale. Clearing everything also threw
     * away the document lists and the staff page, which a renewal cannot affect,
     * and made an already slow-feeling action refetch screens nobody was looking
     * at.
     */
    const newLeaseId = data as string;
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.lease(newLeaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    // The unit's status is derived from its leases, so both change with it.
    if (unitPropertyId) {
      void queryClient.invalidateQueries({ queryKey: keys.propertyUnits(unitPropertyId) });
    }
    // Terms, expiry and lock-in all moved.
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });

    router.push(`/leases/${newLeaseId}`);
  }

  const header = (
    <PageHeader
      title="Renew agreement"
      subtitle={
        lease ? `${lease.tenants?.name ?? 'Tenant'} · ${lease.units?.label ?? ''}` : undefined
      }
      breadcrumbs={[{ label: 'Lease', href: `/leases/${leaseId}` }, { label: 'Renew' }]}
      backHref={`/leases/${leaseId}`}
    />
  );

  if (isPending) {
    return (
      <div className="max-w-3xl">
        {header}
        <SkeletonForm fields={4} label="Loading agreement" />
      </div>
    );
  }

  /*
   * Only when there is nothing to show. This screen refetches on window focus,
   * and a field worker who tabs away on a bad connection and comes back must not
   * find the form they were filling in replaced by an error page. TanStack keeps
   * the last good data through a failed refetch, so having data is exactly the
   * condition for staying put.
   */
  if (loadError && !missing && !lease) {
    return (
      <div className="max-w-3xl">
        {header}
        <ErrorState
          title="Could not load this agreement"
          action={<Button onClick={() => void reloadLease()}>Try again</Button>}
        >
          {loadError.message}
        </ErrorState>
      </div>
    );
  }

  if (missing || !lease) {
    return (
      <div className="max-w-3xl">
        {header}
        <EmptyState title="Not available">
          This agreement either does not exist or is not one of yours.
        </EmptyState>
      </div>
    );
  }

  if (lease.renewal_status === 'renewed') {
    return (
      <div className="max-w-3xl">
        {header}
        <EmptyState title="Already renewed">
          A replacement agreement has already been created from this one. Open the agreement history
          on the lease to find it.
        </EmptyState>
      </div>
    );
  }

  const oldRent = Number(lease.rent_amount);
  // Same parser as the submit path, so the summary cannot say one thing while
  // the request sends another — which is precisely how the old rent used to
  // survive a renewal unnoticed.
  const newRent = rent.trim() === '' ? oldRent : (parsePositiveMoney(rent) ?? Number.NaN);
  const increase = newRent - oldRent;

  /*
   * Starting before the current term is due to finish is a real thing — a tenant
   * re-signs mid-term, or the agreement is replaced — but it is not a plain
   * renewal, and it rewrites the old agreement's end date. Say so before it
   * happens rather than letting somebody discover it in the history afterwards.
   */
  const endsEarly = Boolean(lease.end_date && startDate && startDate <= lease.end_date);

  return (
    <div className="max-w-3xl">
      {header}

      <Panel>
        <form onSubmit={submit} className="space-y-6">
          <InfoNote>
            This creates a new agreement and closes the current one. Rent already owed, payments
            received and the deposit all stay on the old agreement, so its history stays true — you
            will still see and chase anything outstanding there.
          </InfoNote>

          <Fieldset legend="New term" columns={2}>
            <Field
              label="Starts on"
              hint={
                lease.end_date
                  ? `The current agreement runs to ${formatDate(lease.end_date)}.`
                  : 'The current agreement has no end date recorded.'
              }
              required
            >
              <TextInput
                type="date"
                value={startDate}
                onChange={(e) => {
                  setPickedStart(e.target.value);
                  if (e.target.value && !endDate) setPickedEnd(oneYearLess(e.target.value));
                }}
                required
              />
            </Field>

            <Field label="Ends on" hint="Leave blank for an open-ended agreement.">
              <TextInput
                type="date"
                value={endDate}
                min={startDate || undefined}
                onChange={(e) => setPickedEnd(e.target.value)}
              />
            </Field>

            {endsEarly && lease.end_date ? (
              <div className="md:col-span-2">
                <InfoNote>
                  This starts before the current agreement was due to finish on{' '}
                  {formatDate(lease.end_date)}. That agreement will be recorded as having ended on{' '}
                  {formatDate(previousDay(startDate))} instead, with a note of why and what the
                  agreed end date had been.
                </InfoNote>
              </div>
            ) : null}
          </Fieldset>

          <Fieldset legend="Rent" columns={2}>
            <Field label="Monthly rent" required>
              <TextInput
                inputMode="decimal"
                value={rent}
                onChange={(e) => setPickedRent(e.target.value)}
                required
              />
            </Field>

            <Field label="Rent due on day" hint="Day of the month, 1 to 31." required>
              <TextInput
                type="number"
                inputMode="numeric"
                min={1}
                max={31}
                value={dueDay}
                onChange={(e) => setPickedDueDay(e.target.value)}
                required
              />
            </Field>
          </Fieldset>

          {increase !== 0 && Number.isFinite(increase) ? (
            <p className="text-sm text-ink-muted">
              {increase > 0 ? 'An increase of ' : 'A reduction of '}
              <span className="numeric font-semibold text-ink">
                {formatMoney(Math.abs(increase))}
              </span>{' '}
              a month, from {formatMoney(oldRent)}.
            </p>
          ) : null}

          <Fieldset legend="Carry across" columns={1}>
            <label className="flex items-start gap-3">
              <Checkbox
                checked={copyCharges}
                onChange={(e) => setCopyCharges(e.target.checked)}
                className="mt-0.5"
              />
              <span className="text-sm text-ink">
                Copy the recurring charges
                <span className="block text-ink-muted">
                  CAM, parking and the rest, at their current amounts, starting from the new term.
                </span>
              </span>
            </label>

            <label className="mt-3 flex items-start gap-3">
              <Checkbox
                checked={copyParties}
                onChange={(e) => setCopyParties(e.target.checked)}
                className="mt-0.5"
              />
              <span className="text-sm text-ink">
                Copy the people on the agreement
                <span className="block text-ink-muted">
                  Co-lessees, occupants, guarantors and contacts.
                </span>
              </span>
            </label>
          </Fieldset>

          {error ? <ErrorNote>{error}</ErrorNote> : null}

          <FormActions>
            <Button type="button" variant="ghost" onClick={() => router.back()}>
              Cancel
            </Button>
            <Button type="submit" disabled={busy || !startDate}>
              {busy ? 'Renewing…' : 'Create the new agreement'}
            </Button>
          </FormActions>
        </form>
      </Panel>
    </div>
  );
}
