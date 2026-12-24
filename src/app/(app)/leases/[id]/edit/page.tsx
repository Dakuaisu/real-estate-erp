'use client';

import { useParams, useRouter } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useEffect, useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import {
  Button,
  EmptyState,
  ErrorNote,
  ErrorState,
  Field,
  Fieldset,
  FormActions,
  InfoNote,
  PageHeader,
  Panel,
  Select,
  TextInput,
  Textarea,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { isUnreadableMoney, parseMoney, todayISO } from '@/lib/format';
import { keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import {
  PAID_BY_OPTIONS,
  REGISTRATION_STATUS_OPTIONS,
  RENEWAL_STATUS_LABELS,
  RENEWAL_STATUS_OPTIONS,
  type PaidBy,
  type RegistrationStatus,
  type RenewalStatus,
} from '@/lib/types';

type LeaseForEdit = {
  id: string;
  due_day: number;
  deposit: number | null;
  escalation_terms: { notes?: string } | null;
  electricity_rate: number | null;
  start_date: string | null;
  end_date: string | null;
  possession_date: string | null;
  handover_date: string | null;
  notice_period_days: number | null;
  lock_in_months: number | null;
  notice_given_on: string | null;
  renewal_status: RenewalStatus;
  renewal_date: string | null;
  termination_reason: string | null;
  registration_status: RegistrationStatus;
  registration_number: string | null;
  registration_date: string | null;
  stamp_duty_paid_by: PaidBy | null;
  utilities_paid_by: PaidBy | null;
  brokerage_amount: number | null;
  brokerage_paid_by: PaidBy | null;
  parking_slots: number | null;
  tenants: { name: string } | null;
  units: { label: string; properties: { id: string } | null } | null;
};

const COLUMNS =
  'id, due_day, deposit, escalation_terms, electricity_rate, start_date, end_date, ' +
  'possession_date, handover_date, notice_period_days, lock_in_months, notice_given_on, ' +
  'renewal_status, renewal_date, termination_reason, registration_status, registration_number, ' +
  'registration_date, stamp_duty_paid_by, utilities_paid_by, brokerage_amount, brokerage_paid_by, ' +
  // properties(id) so a saved edit can invalidate that property's unit list —
  // this form no longer changes any rent figure — that left the system on
  'parking_slots, tenants(name), units(label, properties(id))';

/** '' out of a form input means "not set", which in the database is NULL. */
const orNull = (v: string) => (v.trim() === '' ? null : v.trim());
// Money and counts both come out of text inputs, so "50,000" has to survive the
// trip. See parseMoney in lib/format.
const numOrNull = (v: string) => parseMoney(v);
const editableRenewalStatuses = RENEWAL_STATUS_OPTIONS.filter(([value]) => value !== 'renewed');

/**
 * Edit the terms of an agreement.
 *
 * The unit and the tenant are deliberately absent. Re-pointing a lease at a
 * different flat or a different person is not an edit — every payment, rent due,
 * meter reading and deposit entry already attached to it would move too, silently
 * rewriting the history of two other records. The database refuses it for the
 * same reason; the supported route is to end this agreement and create a new one,
 * or to renew it.
 *
 * Renewal history is set by renewing an agreement, not by editing terms.
 */
export default function EditLeasePage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const leaseId = params.id;
  const queryClient = useQueryClient();

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * Under the lease's key, so this participates in the cache like everything
   * else: arriving from the lease page finds the row already in memory, and any
   * write that invalidates keys.lease(id) refetches it rather than leaving this
   * form to save terms it read some time ago. Its own sub-key because these
   * twenty-three columns are not what get_lease_page returns; the prefix is
   * what matters for invalidation.
   */
  const {
    data: lease,
    error: loadError,
    isPending,
    refetch: reloadLease,
  } = useQuery({
    queryKey: [...keys.lease(leaseId), 'edit-context'],
    queryFn: async (): Promise<LeaseForEdit> => {
      const { data, error: readError } = await createClient()
        .from('leases')
        .select(COLUMNS)
        .eq('id', leaseId)
        .maybeSingle();

      // A read that failed is not an agreement that does not exist — the
      // sentinel keeps them apart. See the note in log-payment/page.tsx.
      if (readError) throw new Error(friendlyDbError(readError.message));
      if (!data) throw new Error('missing');
      return data as LeaseForEdit;
    },
  });
  const missing = loadError?.message === 'missing';

  const [form, setForm] = useState({
    dueDay: '',
    deposit: '',
    electricityRate: '',
    escalation: '',
    startDate: '',
    endDate: '',
    possessionDate: '',
    handoverDate: '',
    noticePeriodDays: '',
    lockInMonths: '',
    noticeGivenOn: '',
    renewalStatus: 'not_started' as RenewalStatus,
    originalRenewalStatus: 'not_started' as RenewalStatus,
    renewalDate: '',
    terminationReason: '',
    registrationStatus: 'not_required' as RegistrationStatus,
    registrationNumber: '',
    registrationDate: '',
    stampDutyPaidBy: '',
    utilitiesPaidBy: '',
    brokerageAmount: '',
    brokeragePaidBy: '',
    parkingSlots: '',
  });

  const set = <K extends keyof typeof form>(key: K, value: (typeof form)[K]) =>
    setForm((f) => ({ ...f, [key]: value }));

  /*
   * The one place in this folder that does copy the loaded row into state.
   * Twenty-three controlled inputs are driven from a single draft object, and a
   * half-edited draft is not derivable from the row it started as — there is
   * nothing to fall back to per field once somebody has begun.
   *
   * Guarded on the row's id rather than left to run whenever `lease` changes,
   * because unlike the old one-shot read this query refetches: on window focus,
   * and after any write that invalidates keys.lease(id). Re-seeding then would
   * wipe out edits under the hands of whoever was typing them.
   */
  const [seededFor, setSeededFor] = useState<string | null>(null);
  useEffect(() => {
    if (!lease || seededFor === lease.id) return;
    setForm({
      dueDay: String(lease.due_day),
      deposit: lease.deposit != null ? String(lease.deposit) : '',
      electricityRate: lease.electricity_rate != null ? String(lease.electricity_rate) : '',
      escalation: lease.escalation_terms?.notes ?? '',
      startDate: lease.start_date ?? '',
      endDate: lease.end_date ?? '',
      possessionDate: lease.possession_date ?? '',
      handoverDate: lease.handover_date ?? '',
      noticePeriodDays: lease.notice_period_days != null ? String(lease.notice_period_days) : '',
      lockInMonths: lease.lock_in_months != null ? String(lease.lock_in_months) : '',
      noticeGivenOn: lease.notice_given_on ?? '',
      renewalStatus: lease.renewal_status,
      originalRenewalStatus: lease.renewal_status,
      renewalDate: lease.renewal_date ?? '',
      terminationReason: lease.termination_reason ?? '',
      registrationStatus: lease.registration_status,
      registrationNumber: lease.registration_number ?? '',
      registrationDate: lease.registration_date ?? '',
      stampDutyPaidBy: lease.stamp_duty_paid_by ?? '',
      utilitiesPaidBy: lease.utilities_paid_by ?? '',
      brokerageAmount: lease.brokerage_amount != null ? String(lease.brokerage_amount) : '',
      brokeragePaidBy: lease.brokerage_paid_by ?? '',
      parkingSlots: lease.parking_slots != null ? String(lease.parking_slots) : '',
    });
    setSeededFor(lease.id);
  }, [lease, seededFor]);

  const unitPropertyId = lease?.units?.properties?.id;
  const wasRenewed = form.originalRenewalStatus === 'renewed' || lease?.renewal_status === 'renewed';

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    setError(null);

    // Checked here as well as in the database so the message names the field
    // rather than the constraint.
    if (form.registrationStatus === 'registered' && !form.registrationNumber.trim()) {
      setError('An agreement recorded as registered needs its registration number.');
      return;
    }

    // Number('50,000') is NaN, which arrives as null and comes back as a
    // not-null violation quoted at the user. See parseMoney.
    const dueDay = parseMoney(form.dueDay);
    if (dueDay == null || dueDay < 1 || dueDay > 31) {
      setError('The rent due day must be a number between 1 and 31.');
      return;
    }

    // Saving these as they are would clear the figure already on the agreement.
    const unreadable = (
      [
        ['Agreed deposit', form.deposit],
        ['Price per electricity unit', form.electricityRate],
        ['Brokerage', form.brokerageAmount],
      ] as const
    ).find(([, typed]) => isUnreadableMoney(typed));
    if (unreadable) {
      setError(`${unreadable[0]} does not look like a number. Enter it like 50000 or 9.74.`);
      return;
    }

    setBusy(true);
    const { data: updated, error: updateError } = await createClient()
      .from('leases')
      .update({
        due_day: dueDay,
        deposit: numOrNull(form.deposit),
        // Blank means "not sub-metered", a real state, so it clears the rate
        // rather than storing a zero that would bill nothing for ever.
        electricity_rate: numOrNull(form.electricityRate),
        escalation_terms: form.escalation.trim() ? { notes: form.escalation.trim() } : null,
        start_date: orNull(form.startDate),
        end_date: orNull(form.endDate),
        possession_date: orNull(form.possessionDate),
        handover_date: orNull(form.handoverDate),
        notice_period_days: numOrNull(form.noticePeriodDays),
        lock_in_months: numOrNull(form.lockInMonths),
        notice_given_on: orNull(form.noticeGivenOn),
        ...(!wasRenewed && form.renewalStatus !== 'renewed' && form.renewalStatus !== form.originalRenewalStatus
          ? { renewal_status: form.renewalStatus }
          : {}),
        renewal_date: orNull(form.renewalDate),
        termination_reason: orNull(form.terminationReason),
        registration_status: form.registrationStatus,
        registration_number: orNull(form.registrationNumber),
        registration_date: orNull(form.registrationDate),
        stamp_duty_paid_by: orNull(form.stampDutyPaidBy),
        utilities_paid_by: orNull(form.utilitiesPaidBy),
        brokerage_amount: numOrNull(form.brokerageAmount),
        brokerage_paid_by: orNull(form.brokeragePaidBy),
        parking_slots: numOrNull(form.parkingSlots),
      })
      .eq('id', leaseId)
      // A renewal may have happened after this draft was opened. Never write
      // stale terms over the predecessor that the renewal just closed.
      .eq('renewal_status', form.originalRenewalStatus)
      .select('id')
      .maybeSingle();

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    if (!updated) {
      setError('This agreement changed or is no longer available. Reopen Edit lease and check its renewal status before saving.');
      return;
    }
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });

    /*
     * The two this screen used to miss, which renew/page.tsx has always had.
     *
     * This form edits end_date, registration_status, notice_given_on and
     * lock_in_months — the four inputs to get_expiring_soon() — and "Coming up"
     * is cached at STALE.slow, ten minutes. So somebody could change an
     * agreement's end date, open Coming up, and be shown the old picture for
     * long enough to act on it. It also edits terms the property's
     * unit list renders.
     */
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });
    if (unitPropertyId) {
      void queryClient.invalidateQueries({ queryKey: keys.propertyUnits(unitPropertyId) });
    }
    router.push(`/leases/${leaseId}`);
  }

  const header = (
    <PageHeader
      title="Edit agreement"
      subtitle={
        lease ? `${lease.tenants?.name ?? 'Tenant'} · ${lease.units?.label ?? ''}` : undefined
      }
      breadcrumbs={[{ label: 'Lease', href: `/leases/${leaseId}` }, { label: 'Edit' }]}
      backHref={`/leases/${leaseId}`}
    />
  );

  // The skeleton also covers the render between the row arriving and the effect
  // above seeding the draft from it; without that, somebody who came here to
  // change one figure would be shown twenty-three empty boxes first.
  if (isPending || (lease && seededFor !== lease.id)) {
    return (
      <div className="max-w-3xl">
        {header}
        <SkeletonForm fields={6} label="Loading agreement" />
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

  return (
    <div className="max-w-3xl">
      {header}

      <Panel>
        <form onSubmit={submit} className="space-y-7">
          {/*
            No rent amount. What rent is worth left this system on 22 August
            (20260822000800); the due day stays, because it decides when the
            reminder is raised and when the tenant reaches the chase list.
          */}
          <Fieldset legend="Rent" columns={2}>
            <Field label="Rent due on day" hint="Day of the month, 1 to 31." required>
              <TextInput
                type="number"
                inputMode="numeric"
                min={1}
                max={31}
                value={form.dueDay}
                onChange={(e) => set('dueDay', e.target.value)}
                required
              />
            </Field>

            <Field label="Escalation terms" hint="Optional." className="md:col-span-2">
              <Textarea
                rows={2}
                value={form.escalation}
                onChange={(e) => set('escalation', e.target.value)}
                placeholder="e.g. 5% every year from April"
              />
            </Field>
          </Fieldset>

          <Fieldset legend="Term" columns={2}>
            <Field
              label="Starts on"
              hint="Rent is not raised for months before this date."
            >
              <TextInput
                type="date"
                value={form.startDate}
                onChange={(e) => set('startDate', e.target.value)}
              />
            </Field>

            <Field label="Ends on" hint="Leave blank for open ended. Rent stops after this date.">
              <TextInput
                type="date"
                value={form.endDate}
                min={form.startDate || undefined}
                onChange={(e) => set('endDate', e.target.value)}
              />
            </Field>

            <Field label="Possession given on" hint="Optional.">
              <TextInput
                type="date"
                max={todayISO()}
                value={form.possessionDate}
                onChange={(e) => set('possessionDate', e.target.value)}
              />
            </Field>

            <Field label="Handed back on" hint="Optional.">
              <TextInput
                type="date"
                max={todayISO()}
                value={form.handoverDate}
                onChange={(e) => set('handoverDate', e.target.value)}
              />
            </Field>

            <Field label="Notice required" hint="In days.">
              <TextInput
                type="number"
                inputMode="numeric"
                min={0}
                max={365}
                value={form.noticePeriodDays}
                onChange={(e) => set('noticePeriodDays', e.target.value)}
              />
            </Field>

            <Field label="Lock-in" hint="In months from the start date.">
              <TextInput
                type="number"
                inputMode="numeric"
                min={0}
                max={240}
                value={form.lockInMonths}
                onChange={(e) => set('lockInMonths', e.target.value)}
              />
            </Field>

            <Field
              label="Notice served on"
              hint="Fill this in when notice is actually given — it puts the unit on notice."
              className="md:col-span-2"
            >
              <TextInput
                type="date"
                max={todayISO()}
                value={form.noticeGivenOn}
                onChange={(e) => set('noticeGivenOn', e.target.value)}
              />
            </Field>
          </Fieldset>

          <Fieldset legend="Renewal and ending" columns={2}>
            <Field label="Where the renewal stands" hint={wasRenewed ? 'Set when the replacement agreement was created.' : undefined}>
              {wasRenewed ? (
                <TextInput readOnly value={RENEWAL_STATUS_LABELS.renewed} />
              ) : (
                <Select
                  value={form.renewalStatus}
                  onChange={(e) => set('renewalStatus', e.target.value as RenewalStatus)}
                >
                  {editableRenewalStatuses.map(([value, label]) => (
                    <option key={value} value={value}>{label}</option>
                  ))}
                </Select>
              )}
            </Field>

            <Field label="Renewal date" hint="Optional.">
              <TextInput
                type="date"
                value={form.renewalDate}
                onChange={(e) => set('renewalDate', e.target.value)}
              />
            </Field>

            <Field label="Reason for ending" hint="Optional." className="md:col-span-2">
              <TextInput
                value={form.terminationReason}
                onChange={(e) => set('terminationReason', e.target.value)}
                placeholder="e.g. Tenant relocated"
              />
            </Field>
          </Fieldset>

          <Fieldset legend="Registration and costs" columns={2}>
            <Field label="Registration">
              <Select
                value={form.registrationStatus}
                onChange={(e) => set('registrationStatus', e.target.value as RegistrationStatus)}
              >
                {REGISTRATION_STATUS_OPTIONS.map(([value, label]) => (
                  <option key={value} value={value}>
                    {label}
                  </option>
                ))}
              </Select>
            </Field>

            <Field
              label="Registration number"
              required={form.registrationStatus === 'registered'}
            >
              <TextInput
                value={form.registrationNumber}
                onChange={(e) => set('registrationNumber', e.target.value)}
              />
            </Field>

            <Field label="Registered on" hint="Optional.">
              <TextInput
                type="date"
                max={todayISO()}
                value={form.registrationDate}
                onChange={(e) => set('registrationDate', e.target.value)}
              />
            </Field>

            <Field label="Stamp duty paid by">
              <PaidBySelect
                value={form.stampDutyPaidBy}
                onChange={(v) => set('stampDutyPaidBy', v)}
              />
            </Field>

            <Field label="Utilities paid by">
              <PaidBySelect
                value={form.utilitiesPaidBy}
                onChange={(v) => set('utilitiesPaidBy', v)}
              />
            </Field>

            <Field label="Parking slots" hint="Optional.">
              <TextInput
                type="number"
                inputMode="numeric"
                min={0}
                value={form.parkingSlots}
                onChange={(e) => set('parkingSlots', e.target.value)}
              />
            </Field>

            <Field label="Brokerage" hint="Optional.">
              <TextInput
                inputMode="decimal"
                value={form.brokerageAmount}
                onChange={(e) => set('brokerageAmount', e.target.value)}
              />
            </Field>

            <Field label="Brokerage paid by">
              <PaidBySelect
                value={form.brokeragePaidBy}
                onChange={(v) => set('brokeragePaidBy', v)}
              />
            </Field>
          </Fieldset>

          <Fieldset legend="Deposit and electricity" columns={2}>
            <Field
              label="Agreed deposit"
              hint="What was agreed. What has actually been received is recorded on the lease."
            >
              <TextInput
                inputMode="decimal"
                value={form.deposit}
                onChange={(e) => set('deposit', e.target.value)}
              />
            </Field>

            <Field
              label="Price per electricity unit"
              hint="Blank if electricity is not charged separately here."
            >
              <TextInput
                inputMode="decimal"
                value={form.electricityRate}
                onChange={(e) => set('electricityRate', e.target.value)}
                placeholder="e.g. 13"
              />
            </Field>
          </Fieldset>

          <InfoNote>
            Changing the rent or a charge applies to future months. Months already on the
            tenant&apos;s ledger keep the amounts they were raised with.
          </InfoNote>

          {error ? <ErrorNote>{error}</ErrorNote> : null}

          <FormActions>
            <Button type="button" variant="ghost" onClick={() => router.back()}>
              Cancel
            </Button>
            <Button type="submit" disabled={busy}>
              {busy ? 'Saving…' : 'Save changes'}
            </Button>
          </FormActions>
        </form>
      </Panel>
    </div>
  );
}

function PaidBySelect({
  value,
  onChange,
}: {
  value: string;
  onChange: (value: string) => void;
}) {
  return (
    <Select value={value} onChange={(e) => onChange(e.target.value)}>
      <option value="">Not recorded</option>
      {PAID_BY_OPTIONS.map(([v, label]) => (
        <option key={v} value={v}>
          {label}
        </option>
      ))}
    </Select>
  );
}
