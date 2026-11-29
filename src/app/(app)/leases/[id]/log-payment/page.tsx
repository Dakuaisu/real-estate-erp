'use client';

import { useParams } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import {
  Button,
  ButtonLink,
  ErrorNote,
  ErrorState,
  Field,
  Fieldset,
  FormActions,
  InfoNote,
  PageHeader,
  Panel,
  Select,
  StatBlock,
  SuccessNote,
  TextInput,
} from '@/components/ui';
import { addYears, formatDate, formatMoney, parsePositiveMoney, todayInIndiaISO } from '@/lib/format';
import { billPaymentRefusal } from '@/lib/bill-payment';
import { friendlyDbError } from '@/lib/errors';
import { keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import { createClient } from '@/lib/supabase/client';
import { PAYMENT_MODES, type LeaseBalance } from '@/lib/types';

/**
 * Logging a payment — ONE continuous action (Build Spec Section 7.2).
 *
 * Amount, date and mode are saved; the balance is recomputed through
 * get_lease_balance(); and if anything is still owed, the very same screen asks
 * for the date the rest is expected. There is no separate screen, button, table
 * or concept for that date — it is a field on the lease, captured here and
 * nowhere else (Section 11).
 *
 * The follow-up question is a date picker only. The amount is always the
 * remaining balance, so there is deliberately no amount input.
 *
 * Layout stays a single narrow column at every width: this is one focused task,
 * and spreading three fields across a 1400px screen would make it harder, not
 * easier.
 */

/**
 * 'balance_unavailable' matters: the payment insert and the balance read are two
 * separate calls, and the first one having succeeded is not something we can undo.
 * Showing an error on a still-armed form would invite the person to tap Save
 * again and record the payment twice.
 */
type Stage = 'form' | 'follow_up' | 'done' | 'balance_unavailable';

type LeaseContext = {
  id: string;
  tenants: { id: string; name: string } | null;
  units: { label: string; properties: { name: string } | null } | null;
};

export default function LogPaymentPage() {
  const params = useParams<{ id: string }>();
  const leaseId = params.id;
  const queryClient = useQueryClient();

  const [stage, setStage] = useState<Stage>('form');

  /*
   * Under the lease's key, so this participates in the cache like everything
   * else: coming back to this form is instant, and logging a payment — which
   * invalidates keys.lease(id) — refetches it rather than leaving a stale
   * tenant name on screen. Its own sub-key because the column list here is not
   * the one get_lease_page returns; the prefix is what matters for invalidation.
   */
  const {
    data: loaded,
    error: loadError,
    isPending: leasePending,
    refetch: reloadLease,
  } = useQuery({
    queryKey: [...keys.lease(leaseId), 'payment-context'],
    queryFn: async (): Promise<LeaseContext> => {
      const { data, error: readError } = await createClient()
        .from('leases')
        .select('id, tenants(id, name), units(label, properties(name))')
        .eq('id', leaseId)
        .maybeSingle();

      if (readError) throw new Error(friendlyDbError(readError.message));
      if (!data) throw new Error('missing');
      return data as LeaseContext;
    },
  });
  const missing = loadError?.message === 'missing';

  const [amount, setAmount] = useState('');
  const [paidDate, setPaidDate] = useState(todayInIndiaISO);
  const [mode, setMode] = useState<string>(PAYMENT_MODES[0]);

  const [savedAmount, setSavedAmount] = useState(0);
  const [balance, setBalance] = useState<LeaseBalance | null>(null);
  const [expectedDate, setExpectedDate] = useState('');

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const billsQuery = useQuery({
    queryKey: [...keys.lease(leaseId), 'payment-balance'],
    queryFn: () => rpc<LeaseBalance | null>('get_lease_balance', { p_lease_id: leaseId, p_period_limit: 0 }),
    enabled: Boolean(loaded) && stage === 'form',
  });
  const today = todayInIndiaISO();
  const latestExpectedDate = addYears(today, 2);
  const rentHref = `/leases/${leaseId}#rent-reminders`;

  const tenantName = loaded?.tenants?.name ?? 'Tenant';
  const place =
    loaded
      ? [loaded.units?.label, loaded.units?.properties?.name].filter(Boolean).join(' · ')
      : '';

  async function savePayment(event: React.FormEvent) {
    event.preventDefault();
    /*
     * The guard every sibling form carries, and the one place it was missing.
     *
     * A double tap here inserts two payments. payments_no_same_day_duplicate
     * catches the identical-amount-same-method case, but not two taps that
     * differ by a keystroke — and a tenant credited twice is money the landlord
     * never collects, discovered at a reconciliation weeks later.
     */
    if (busy) return;
    setError(null);

    /*
     * The most-used field in the application, and the one place Number() was
     * still being used on money. This is a type="text" field so a phone shows a
     * keypad, which means people type 50,000 and ₹50,000 — both of which
     * Number() reads as NaN, producing "Enter the amount received." on a field
     * that visibly contains an amount. parsePositiveMoney strips the rupee sign
     * and the grouping commas, which is what the six other money fields in this
     * app already do.
     */
    const value = parsePositiveMoney(amount);
    if (value == null) {
      setError('Enter the amount received as a number, for example 50000 or 50,000.');
      return;
    }

    setBusy(true);
    const supabase = createClient();

    const {
      data: { user },
    } = await supabase.auth.getUser();

    if (!user) {
      setBusy(false);
      setError('Your session has expired. Please sign in again.');
      return;
    }

    // The displayed amount can be stale when a second clerk logs a payment.
    // Check the latest balance before inserting, and fail closed on a read error.
    const latest = await billsQuery.refetch();
    if (latest.isError || !latest.data) {
      setBusy(false);
      setError('Could not check what is still due. No payment was saved. Try again.');
      return;
    }
    const refusal = billPaymentRefusal(value, latest.data.total_outstanding);
    if (refusal) {
      setBusy(false);
      setError(refusal);
      return;
    }

    const { error: insertError } = await supabase.from('payments').insert({
      lease_id: leaseId,
      amount: value,
      paid_date: paidDate,
      mode,
      logged_by: user.id,
    });

    if (insertError) {
      setBusy(false);
      setError(friendlyDbError(insertError.message));
      return;
    }

    // Past this point the payment is recorded. Nothing below may send the person
    // back to the form.
    setSavedAmount(value);
    await loadBalance();
    setBusy(false);
  }

  /** Recomputes the balance from the FIFO function — never from arithmetic here. */
  async function loadBalance() {
    setError(null);

    const { data, error: balanceError } = await createClient().rpc('get_lease_balance', {
      p_lease_id: leaseId,
      p_period_limit: 0,
    });

    if (balanceError || !data) {
      setStage('balance_unavailable');
      setError(balanceError ? friendlyDbError(balanceError.message) : 'The updated balance is unavailable.');
      return;
    }

    const next = (data ?? null) as LeaseBalance | null;
    setBalance(next);
    // A payment moves the balance, the ledger, whether this tenant belongs on the
    // follow-up list, and the figure shown against them in the tenant directory.
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    /*
     * And the property, which is where this payment was most likely started
     * from. Its per-unit row shows "Owed" straight out of rent_dues minus
     * payments and gates a "Log payment" button on that figure being above zero.
     * Without this, a manager who collects rent, records it, and presses Back
     * finds the same unit still showing the same amount owed and still offering
     * to log a payment against it.
     */
    void queryClient.invalidateQueries({ queryKey: keys.properties });
    setStage(next && Number(next.total_outstanding) > 0 ? 'follow_up' : 'done');
  }

  async function retryBalance() {
    setBusy(true);
    await loadBalance();
    setBusy(false);
  }

  async function saveExpectedDate() {
    if (busy) return;
    setError(null);
    if (!expectedDate) {
      setError('Choose a date, or tap Skip.');
      return;
    }
    if (expectedDate < today || expectedDate > latestExpectedDate) {
      setError('Choose an expected payment date between today and two years from now.');
      return;
    }

    setBusy(true);
    const { error: updateError } = await createClient()
      .from('leases')
      .update({ expected_payment_date: expectedDate })
      .eq('id', leaseId);

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    // The expected date decides whether this lease shows on the follow-up list
    // today, so that list is stale the moment it is set.
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    setStage('done');
  }

  const outstanding = Number(balance?.total_outstanding ?? 0);

  if (leasePending) {
    return (
      <div className="max-w-xl">
        <PageHeader title="Log a payment" backHref={`/leases/${leaseId}`} />
        <SkeletonForm fields={3} label="Loading lease" />
      </div>
    );
  }

  /*
   * A read that FAILED and a lease that does not exist are different facts, and
   * this screen used to report the second whenever the first happened. A dropped
   * mobile signal, an expired session or a transient database error all fell
   * through to "not one of yours", which is the one message guaranteed to make a
   * property manager believe their access is broken. A read error and a missing
   * row are still told apart — the query throws a sentinel for the second — and
   * a failure comes with a way to try again.
   */
  /*
   * Only when there is nothing to show. This screen refetches on window focus,
   * and a field worker who tabs away on a bad connection and comes back must not
   * find the form they were filling in replaced by an error page. TanStack keeps
   * the last good data through a failed refetch, so having data is exactly the
   * condition for staying put.
   */
  if (loadError && !missing && !loaded) {
    return (
      <div className="max-w-xl">
        <PageHeader title="Log a payment" backHref={`/leases/${leaseId}`} />
        <ErrorState
          title="Could not load this lease"
          action={<Button onClick={() => void reloadLease()}>Try again</Button>}
        >
          {loadError.message}
        </ErrorState>
      </div>
    );
  }

  if (missing || !loaded) {
    return (
      <div className="max-w-xl">
        <PageHeader title="Lease not found" backHref="/" />
        <ErrorNote>This lease either does not exist or is not one of yours.</ErrorNote>
      </div>
    );
  }

  return (
    <div className="max-w-xl">
      <PageHeader
        title={stage === 'form' ? 'Log electricity and charge payment' : 'Payment saved'}
        subtitle={`${tenantName}${place ? ` · ${place}` : ''}`}
        breadcrumbs={[
          { label: 'Follow up today', href: '/' },
          { label: tenantName, href: `/leases/${leaseId}` },
          { label: 'Log a payment' },
        ]}
        backHref={`/leases/${leaseId}`}
      />

      <Panel>
        {stage === 'form' ? (
          <form onSubmit={savePayment} className="space-y-6">
            <div className="space-y-2">
              <p className="font-medium text-ink">
                Electricity and charges still due:{' '}
                {billsQuery.data ? formatMoney(billsQuery.data.total_outstanding) : billsQuery.isPending ? 'Checking…' : 'Unavailable'}
              </p>
              <InfoNote>Only enter money received for electricity and charges. If rent was received, mark it on the lease instead.</InfoNote>
              <ButtonLink href={rentHref} variant="secondary" size="sm">Go to rent reminders</ButtonLink>
            </div>
            <Fieldset>
              <Field label="Amount received for electricity and charges" required>
                <TextInput
                  inputMode="decimal"
                  autoFocus
                  value={amount}
                  onChange={(e) => setAmount(e.target.value)}
                  required
                />
              </Field>

              <Field label="Date received" required>
                <TextInput
                  type="date"
                  value={paidDate}
                  max={today}
                  onChange={(e) => setPaidDate(e.target.value)}
                  required
                />
              </Field>

              <Field label="How was it paid?" required>
                <Select value={mode} onChange={(e) => setMode(e.target.value)}>
                  {PAYMENT_MODES.map((m) => (
                    <option key={m} value={m}>
                      {m}
                    </option>
                  ))}
                </Select>
              </Field>
            </Fieldset>

            {error ? <ErrorNote>{error}</ErrorNote> : null}

            <FormActions>
              <Button type="submit" full disabled={busy || billsQuery.isPending} className="md:w-auto">
                {busy ? 'Saving…' : 'Save payment'}
              </Button>
            </FormActions>
          </form>
        ) : null}

        {/*
          Still owed, so the same screen immediately asks when the rest is
          coming. No navigation happened between saving the payment and this
          question — from the manager's point of view it is one action.
        */}
        {stage === 'follow_up' ? (
          <div className="space-y-5">
            <SuccessNote>
              {formatMoney(savedAmount)} received from {tenantName} — saved.
            </SuccessNote>

            <div className="rounded-panel border border-warning-line bg-warning-soft px-4 py-3.5">
              <StatBlock size="md" label="Electricity and charges still due" value={formatMoney(outstanding)} tone="overdue" />
            </div>

            <Field
              label={`When will they pay the rest of ${formatMoney(outstanding)}?`}
              hint="Optional. We will bring this tenant back up on that date."
            >
              <TextInput
                type="date"
                value={expectedDate}
                min={today}
                max={latestExpectedDate}
                onChange={(e) => setExpectedDate(e.target.value)}
                autoFocus
              />
            </Field>

            {error ? <ErrorNote>{error}</ErrorNote> : null}

            <div className="flex flex-col gap-2 border-t border-line pt-4 md:flex-row-reverse md:justify-start">
              <Button type="button" disabled={busy} onClick={saveExpectedDate}>
                {busy ? 'Saving…' : 'Save this date'}
              </Button>
              <Button type="button" variant="ghost" onClick={() => setStage('done')}>
                Skip — no date agreed
              </Button>
            </div>
          </div>
        ) : null}

        {/*
          The payment is saved but we could not read the new balance. Offer to
          retry that read only — never the payment.
        */}
        {stage === 'balance_unavailable' ? (
          <div className="space-y-5">
            <SuccessNote>
              {formatMoney(savedAmount)} received from {tenantName} — saved.
            </SuccessNote>

            <InfoNote>
              The payment is recorded. We just could not load the updated balance, so we cannot tell
              you what is still due. Do not enter the payment again.
            </InfoNote>

            {error ? <ErrorNote>{error}</ErrorNote> : null}

            <div className="flex flex-col gap-2 border-t border-line pt-4 sm:flex-row">
              <Button type="button" disabled={busy} onClick={retryBalance}>
                {busy ? 'Checking…' : 'Show the balance'}
              </Button>
              <ButtonLink href={rentHref} variant="secondary">
                Go to rent reminders
              </ButtonLink>
              <ButtonLink href="/" variant="ghost">
                Back to follow-up list
              </ButtonLink>
            </div>
          </div>
        ) : null}

        {stage === 'done' ? (
          <div className="space-y-5">
            <SuccessNote>
              {formatMoney(savedAmount)} received from {tenantName} — saved.
            </SuccessNote>

            {outstanding > 0 ? (
              <div className="rounded-panel border border-warning-line bg-warning-soft px-4 py-3.5">
                <StatBlock
                  size="md"
                  label="Electricity and charges still due"
                  value={formatMoney(outstanding)}
                  tone="overdue"
                  hint={
                    expectedDate ? (
                      <span className="numeric">Expected by {formatDate(expectedDate)}.</span>
                    ) : (
                      <span>No date agreed — this tenant stays on your follow-up list.</span>
                    )
                  }
                />
              </div>
            ) : (
              <div className="rounded-panel border border-positive-line bg-positive-soft px-4 py-3.5">
                <p className="font-semibold text-positive">No electricity or charges are due.</p>
                {balance && balance.credit > 0 ? (
                  <p className="mt-1 text-sm text-positive">
                    {formatMoney(balance.credit)} is credit toward future electricity and charges.
                  </p>
                ) : null}
              </div>
            )}

            <div className="flex flex-col gap-2 border-t border-line pt-4 sm:flex-row">
              <ButtonLink href="/">Back to follow-up list</ButtonLink>
              <ButtonLink href={rentHref} variant="secondary">
                Go to rent reminders
              </ButtonLink>
            </div>
          </div>
        ) : null}
      </Panel>
    </div>
  );
}
