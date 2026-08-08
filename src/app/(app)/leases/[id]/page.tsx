'use client';

import { useParams } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useCallback, useState } from 'react';
import {
  useCanLogPayments,
  useCanManagePortfolio,
  useCanRecordReadings,
  useIsOwnerAdmin,
} from '@/components/AppShell';
import { BalanceBreakdown } from '@/components/BalanceBreakdown';
import { LeaseChargesPanel } from '@/components/LeaseChargesPanel';
import { LeaseDepositPanel } from '@/components/LeaseDepositPanel';
import { LeaseHistoryPanel } from '@/components/LeaseHistoryPanel';
import { LeasePartiesPanel } from '@/components/LeasePartiesPanel';
import { WhatsAppButton, WhatsAppLink } from '@/components/WhatsAppButton';
import { SkeletonDetail } from '@/components/skeletons';
import {
  Badge,
  Button,
  ButtonLink,
  Card,
  DetailList,
  EmptyState,
  ErrorNote,
  ErrorState,
  Field,
  InlineLink,
  Loading,
  PageHeader,
  Panel,
  StatBlock,
  StickyActions,
  Table,
  Td,
  TextInput,
  Th,
  Tr,
} from '@/components/ui';
import {
  addMonths,
  formatDate,
  formatMoney,
  formatPeriod,
  ordinal,
  parsePositiveMoney,
  todayISO,
} from '@/lib/format';
import { friendlyDbError } from '@/lib/errors';
import { keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import { createClient } from '@/lib/supabase/client';
import {
  PAID_BY_LABELS,
  REGISTRATION_STATUS_LABELS,
  RENEWAL_STATUS_LABELS,
  type AgreementHistoryRow,
  type ElectricityReading,
  type ExpectedPaymentHistory,
  type LeaseBalance,
  type LeaseCharge,
  type LeaseDeposit,
  type LeaseParty,
  type PaidBy,
  type Payment,
  type RegistrationStatus,
  type RenewalStatus,
} from '@/lib/types';

/**
 * Lease record.
 *
 * Hierarchy is the whole point of this screen: the balance, the expected payment
 * date and the two actions come first and stay first. The ledger and payment
 * history sit below as scannable tables. Reference detail and owner-only
 * maintenance move into a side column on desktop, where they are available without
 * competing for attention — the maintenance block is deliberately muted and
 * collapsed.
 */

type LeaseDetail = {
  id: string;
  rent_amount: number;
  due_day: number;
  deposit: number | null;
  escalation_terms: { notes?: string } | null;
  electricity_rate: number | null;
  expected_payment_date: string | null;
  status: 'active' | 'ended';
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
  renewed_from_lease_id: string | null;
  registration_status: RegistrationStatus;
  registration_number: string | null;
  registration_date: string | null;
  stamp_duty_paid_by: PaidBy | null;
  utilities_paid_by: PaidBy | null;
  brokerage_amount: number | null;
  brokerage_paid_by: PaidBy | null;
  parking_slots: number | null;
  tenants: { id: string; name: string; phone: string } | null;
  units: { id: string; label: string; properties: { id: string; name: string } | null } | null;
};

/**
 * Everything this screen renders, as one payload from get_lease_page().
 *
 * This used to be nine requests: five from here, then one each from the charges,
 * deposit, parties and history panels as they mounted — so the second four could
 * not even begin until React had rendered the first five. One round trip now,
 * and the panels are handed their data instead of going to fetch it.
 */
type LeasePageData = {
  lease: LeaseDetail;
  balance: LeaseBalance | null;
  deposit: LeaseDeposit | null;
  payments: Payment[];
  expected_payment_history: ExpectedPaymentHistory[];
  electricity_readings: ElectricityReading[];
  charges: LeaseCharge[];
  parties: LeaseParty[];
  agreement_history: AgreementHistoryRow[];
  /** Totals across everything; these say how much of the detail was sent. */
  payments_total: number;
  agreement_history_total: number;
};

export default function LeaseDetailPage() {
  const params = useParams<{ id: string }>();
  const leaseId = params.id;

  const isOwnerAdmin = useIsOwnerAdmin();
  const canLogPayments = useCanLogPayments();
  const canManage = useCanManagePortfolio();
  const canRecordReadings = useCanRecordReadings();

  const queryClient = useQueryClient();

  const { data, error, isPending, refetch } = useQuery({
    queryKey: keys.leasePage(leaseId),
    queryFn: () => rpc<LeasePageData | null>('get_lease_page', { p_lease_id: leaseId }),
  });

  /*
   * Anything written on this screen invalidates the whole lease, not just the
   * panel that changed. A payment moves the balance AND the month-by-month
   * ledger AND whether this tenant belongs on the follow-up list; a charge moves
   * the balance too. Invalidating the branch is both correct and cheap, because
   * refetching it is now a single request.
   *
   * The tenant branch goes with it. Adding a charge or a deposit entry here
   * changes what the tenant owes, and their own screen shows that total — the
   * screens are separate, the money is not.
   */
  const load = useCallback(() => {
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });

    /*
     * And the two screens outside this branch that read what gets written here.
     *
     * keys.properties is the root, so it covers propertyUnits(id) by prefix.
     * get_unit_directory derives a unit's status badge, tenant, rent and
     * "Owed" column from the ACTIVE lease, so ending one leaves the property
     * page showing the unit occupied by a tenant who has gone, with an "Open
     * lease" button and no "Add lease" link — and a payment logged here leaves
     * the unit still reading "₹45,000 owed" with a "Log payment" button beside
     * it, which is an invitation to collect the same money twice. Deliberately
     * the root rather than propertyUnits(id): reaching the property id here
     * means threading it out of the nested payload, and the note at the top of
     * lib/query.ts already settles this — an invalidate only refetches what is
     * mounted and marks the rest stale.
     *
     * keys.upcomingAll because get_expiring_soon is built entirely from
     * `status = 'active'`, so ending an agreement should drop its expiry, notice
     * and registration rows. The edit and renew screens both already do this;
     * this screen is where "Mark as ended" actually lives, and it did not.
     */
    void queryClient.invalidateQueries({ queryKey: keys.properties });
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });
  }, [queryClient, leaseId]);

  const lease = data?.lease ?? null;
  const balance = data?.balance ?? null;
  const payments = data?.payments ?? [];
  const history = data?.expected_payment_history ?? [];
  const readings = data?.electricity_readings ?? [];
  const paymentsTotal = data?.payments_total ?? 0;

  if (isPending) {
    return (
      <>
        <PageHeader title="Lease" backHref="/" />
        <SkeletonDetail label="Loading lease" />
      </>
    );
  }

  /*
   * A failed read and a missing record are different facts, and this screen used
   * to tell the user the second one whenever the first happened. A dropped
   * signal, an expired session or a transient database error all landed in the
   * branch below, so a property manager standing in the building was told the
   * agreement was not one of theirs. Say what actually happened, and offer the
   * retry.
   *
   * Rendered as-is, NOT through friendlyDbError. This error comes from rpc(),
   * which already mapped it before throwing — so mapping a second time was
   * feeding a finished English sentence back into a function that matches on
   * Postgres text. Nothing matches, and the fallback branch replaces it with
   * "Something went wrong (ref …)": 22 of the 23 messages that function can
   * produce were destroyed on the way to this screen, including the two that
   * tell a user what to actually do — check your connection, and you do not have
   * permission. The setError(friendlyDbError(...)) calls further down are a
   * different case: those are fed raw PostgREST errors and still need mapping.
   */
  if (error) {
    return (
      <>
        <PageHeader title="Lease" backHref="/" breadcrumbs={[{ label: 'Follow up today', href: '/' }, { label: 'Lease' }]} />
        <ErrorState
          title="Could not load this lease"
          action={<Button onClick={() => void refetch()}>Try again</Button>}
        >
          {error.message}
        </ErrorState>
      </>
    );
  }

  if (!lease) {
    return (
      <>
        <PageHeader title="Lease not found" backHref="/" breadcrumbs={[{ label: 'Follow up today', href: '/' }, { label: 'Lease' }]} />
        <EmptyState title="Not available">
          This lease either does not exist or is not one of yours.
        </EmptyState>
      </>
    );
  }

  const tenantName = lease.tenants?.name ?? 'Tenant';
  const propertyName = lease.units?.properties?.name ?? 'Property';
  const outstanding = Number(balance?.total_outstanding ?? 0);
  const owes = outstanding > 0;

  const reminder = lease.tenants
    ? {
        tenantName,
        tenantPhone: lease.tenants.phone,
        propertyName,
        unitLabel: lease.units?.label,
        totalOutstanding: outstanding,
        oldestUnpaidDueDate: balance?.oldest_unpaid_due_date ?? null,
        expectedPaymentDate: lease.expected_payment_date,
      }
    : null;

  return (
    <>
      <PageHeader
        title={tenantName}
        subtitle={`${lease.units?.label ?? ''} · ${propertyName}`}
        breadcrumbs={[
          { label: 'Follow up today', href: '/' },
          { label: tenantName, href: `/tenants/${lease.tenants?.id ?? ''}` },
          { label: 'Lease' },
        ]}
        backHref="/"
        actions={
          <div className="flex items-center gap-2">
            {lease.status === 'ended' ? <Badge tone="neutral">Lease ended</Badge> : null}
            {canManage && lease.renewal_status !== 'renewed' ? (
              <ButtonLink href={`/leases/${leaseId}/renew`} variant="secondary" size="sm">
                Renew
              </ButtonLink>
            ) : null}
            {canManage ? (
              <ButtonLink href={`/leases/${leaseId}/edit`} variant="secondary" size="sm">
                Edit lease
              </ButtonLink>
            ) : null}
          </div>
        }
      />

      <div className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_22.5rem] lg:items-start">
        {/* ---------------------------------------------------------------
         * Main column: money first.
         * ------------------------------------------------------------ */}
        <div className="space-y-5">
          <Card className="p-5 md:p-6">
            <div className="flex flex-wrap items-start justify-between gap-x-8 gap-y-4">
              <StatBlock
                label={owes ? 'Amount due now' : 'Balance'}
                value={owes ? formatMoney(outstanding) : 'Nothing due'}
                tone={owes ? 'overdue' : 'paid'}
                hint={
                  owes && lease.expected_payment_date ? (
                    <span className="numeric">
                      Expected by {formatDate(lease.expected_payment_date)}
                    </span>
                  ) : !owes && balance && balance.credit > 0 ? (
                    <span>
                      {formatMoney(balance.credit)} paid in advance — used against next month
                      automatically.
                    </span>
                  ) : undefined
                }
              />

              <dl className="grid grid-cols-2 gap-x-8 gap-y-3 text-sm sm:flex sm:gap-8">
                <div>
                  <dt className="text-ink-muted">Monthly rent</dt>
                  <dd className="numeric mt-0.5 font-semibold text-ink">
                    {formatMoney(lease.rent_amount)}
                  </dd>
                </div>
                <div>
                  <dt className="text-ink-muted">Rent due on</dt>
                  <dd className="mt-0.5 font-semibold text-ink">{ordinal(lease.due_day)}</dd>
                </div>
              </dl>
            </div>

            {/* Actions: inline from tablet up, and pinned to the bottom of the
                screen on mobile via StickyActions below. */}
            <div className="mt-5 hidden items-center gap-2 border-t border-line pt-5 md:flex md:flex-wrap">
              {canLogPayments ? (
                <ButtonLink href={`/leases/${leaseId}/log-payment`}>Log payment</ButtonLink>
              ) : null}
              {canRecordReadings ? (
                <ButtonLink href={`/leases/${leaseId}/record-reading`} variant="secondary">
                  Record meter reading
                </ButtonLink>
              ) : null}
              {owes && reminder ? (
                <div className="min-w-0 flex-1">
                  <WhatsAppButton context={reminder} />
                </div>
              ) : null}
            </div>
          </Card>

          <Panel
            title="Rent, month by month"
            description="Oldest first. Payments are applied to the oldest unpaid month before the next one."
            padded={false}
          >
            {balance ? (
              <div className="px-4 py-4 md:px-0 md:py-0">
                <BalanceBreakdown balance={balance} />
              </div>
            ) : (
              <Loading label="Loading…" />
            )}
          </Panel>

          <LeaseChargesPanel
            leaseId={leaseId}
            dueDay={lease.due_day}
            charges={data?.charges ?? []}
            canManage={canManage}
            isOwnerAdmin={isOwnerAdmin}
            onChanged={load}
          />

          <ElectricityPanel
            leaseId={leaseId}
            rate={lease.electricity_rate}
            readings={readings}
            canRecord={canRecordReadings}
          />

          <LeaseDepositPanel
            leaseId={leaseId}
            deposit={data?.deposit ?? null}
            canManage={canManage}
            isOwnerAdmin={isOwnerAdmin}
            onChanged={load}
          />

          <Panel
            title="Payments received"
            description={
              paymentsTotal > payments.length
                ? `Showing the ${payments.length} most recent of ${paymentsTotal}`
                : payments.length
                  ? `${payments.length} recorded`
                  : undefined
            }
            padded={false}
          >
            {payments.length === 0 ? (
              <div className="p-4">
                <EmptyState title="No payments recorded yet">
                  Payments logged against this lease will appear here, newest first.
                </EmptyState>
              </div>
            ) : (
              <>
                <ul className="divide-y divide-line md:hidden">
                  {payments.map((payment) => (
                    <li key={payment.id} className="flex items-center justify-between gap-3 px-4 py-3">
                      <div>
                        <p className="numeric font-semibold text-ink">
                          {formatMoney(payment.amount)}
                        </p>
                        <p className="numeric text-sm text-ink-subtle">
                          {formatDate(payment.paid_date)}
                        </p>
                      </div>
                      <Badge tone="neutral">{payment.mode}</Badge>
                    </li>
                  ))}
                </ul>

                <Table className="hidden md:table">
                  <thead>
                    <Tr>
                      <Th>Date received</Th>
                      <Th>How it was paid</Th>
                      <Th align="right">Amount</Th>
                    </Tr>
                  </thead>
                  <tbody>
                    {payments.map((payment) => (
                      <Tr key={payment.id}>
                        <Td className="numeric text-ink">{formatDate(payment.paid_date)}</Td>
                        <Td className="text-ink-muted">{payment.mode}</Td>
                        <Td align="right" className="numeric font-semibold text-ink">
                          {formatMoney(payment.amount)}
                        </Td>
                      </Tr>
                    ))}
                  </tbody>
                </Table>
              </>
            )}
          </Panel>

          <LeasePartiesPanel
            leaseId={leaseId}
            parties={data?.parties ?? []}
            canManage={canManage}
            isOwnerAdmin={isOwnerAdmin}
            onChanged={load}
          />

          <LeaseHistoryPanel
            rows={data?.agreement_history ?? []}
            currentLeaseId={leaseId}
          />
        </div>

        {/* ---------------------------------------------------------------
         * Side column: reference and administration.
         * ------------------------------------------------------------ */}
        <aside className="space-y-5">
          <Panel title="Lease details">
            <DetailList
              items={[
                {
                  label: 'Tenant',
                  value: lease.tenants ? (
                    <InlineLink href={`/tenants/${lease.tenants.id}`}>{tenantName}</InlineLink>
                  ) : (
                    '—'
                  ),
                },
                {
                  label: 'Property',
                  value: lease.units?.properties ? (
                    <InlineLink href={`/properties/${lease.units.properties.id}`}>
                      {propertyName}
                    </InlineLink>
                  ) : (
                    '—'
                  ),
                },
                { label: 'Unit', value: lease.units?.label ?? '—' },
                { label: 'Monthly rent', value: formatMoney(lease.rent_amount) },
                { label: 'Rent due on', value: `${ordinal(lease.due_day)} of the month` },
                {
                  label: 'Electricity',
                  value:
                    lease.electricity_rate != null
                      ? `${formatMoney(lease.electricity_rate)} per unit`
                      : 'Not billed here',
                },
                {
                  label: 'Deposit held',
                  value: lease.deposit != null ? formatMoney(lease.deposit) : '—',
                },
                { label: 'Escalation terms', value: lease.escalation_terms?.notes ?? '—' },
                {
                  label: 'Status',
                  value: lease.status === 'active' ? 'Active' : 'Ended',
                },
              ]}
            />
          </Panel>

          <TermPanel lease={lease} />
          <RegistrationPanel lease={lease} />

          {history.length > 0 ? (
            <Panel
              title="Past expected dates"
              description="Whether earlier dates were met — useful background before you call."
              padded={false}
            >
              <ul className="divide-y divide-line">
                {history.map((row) => (
                  <li
                    key={row.id}
                    className="flex items-center justify-between gap-3 px-4 py-2.5 md:px-5"
                  >
                    <span className="numeric text-sm text-ink">{formatDate(row.expected_date)}</span>
                    {row.outcome === 'kept' ? (
                      <Badge tone="paid">Paid</Badge>
                    ) : (
                      <Badge tone="partial">Not paid</Badge>
                    )}
                  </li>
                ))}
              </ul>
            </Panel>
          ) : null}

          {canManage ? (
            <LeaseTools lease={lease} isOwnerAdmin={isOwnerAdmin} onChanged={load} />
          ) : null}
        </aside>
      </div>

      {/*
        Mobile: the two field actions pinned above the navigation, so a manager on a
        doorstep never has to scroll back up. Hidden from tablet up, where the same
        actions are already visible in the balance card.
      */}
      {canLogPayments || (owes && reminder) ? (
        <StickyActions>
          {owes && reminder ? (
            <span className="flex-1">
              <WhatsAppLink context={reminder} full />
            </span>
          ) : null}
          {canLogPayments ? (
            <ButtonLink href={`/leases/${leaseId}/log-payment`} full className="flex-1">
              Log payment
            </ButtonLink>
          ) : null}
        </StickyActions>
      ) : null}
    </>
  );
}

/**
 * The term.
 *
 * Rendered only when at least one date or period is on file, so a lease entered
 * before these fields existed does not grow a panel of dashes. Everything here
 * is reference material, which is why it sits in the side column rather than
 * competing with the balance.
 */
function TermPanel({ lease }: { lease: LeaseDetail }) {
  const hasTerm =
    lease.start_date ||
    lease.end_date ||
    lease.possession_date ||
    lease.handover_date ||
    lease.notice_period_days != null ||
    lease.lock_in_months != null ||
    lease.notice_given_on ||
    lease.renewal_status !== 'not_started';

  if (!hasTerm) return null;

  /*
   * Two bugs used to live in this one expression. `setMonth` overflows, so a
   * lock-in starting 31 January ended on 3 March; and the toISOString()
   * round-trip took a day off in IST, so a 12-month lock-in from 15 January
   * 2026 was shown as ending 14 January 2027 — telling a tenant their lock-in
   * expired a day before it did.
   */
  const lockInEnds =
    lease.start_date && lease.lock_in_months
      ? addMonths(lease.start_date, lease.lock_in_months)
      : null;

  const items: Array<{ label: string; value: React.ReactNode }> = [
    { label: 'Starts', value: lease.start_date ? formatDate(lease.start_date) : '—' },
    { label: 'Ends', value: lease.end_date ? formatDate(lease.end_date) : 'Open ended' },
  ];

  if (lease.possession_date)
    items.push({ label: 'Possession given', value: formatDate(lease.possession_date) });
  if (lease.handover_date)
    items.push({ label: 'Handed back', value: formatDate(lease.handover_date) });
  if (lease.notice_period_days != null)
    items.push({ label: 'Notice required', value: `${lease.notice_period_days} days` });
  if (lease.lock_in_months != null)
    items.push({
      label: 'Lock-in',
      value: `${lease.lock_in_months} months${lockInEnds ? ` · to ${formatDate(lockInEnds)}` : ''}`,
    });
  if (lease.notice_given_on)
    items.push({ label: 'Notice served', value: formatDate(lease.notice_given_on) });
  if (lease.renewal_status !== 'not_started')
    items.push({ label: 'Renewal', value: RENEWAL_STATUS_LABELS[lease.renewal_status] });
  if (lease.renewal_date)
    items.push({ label: 'Renewal date', value: formatDate(lease.renewal_date) });
  if (lease.termination_reason)
    items.push({ label: 'Reason for ending', value: lease.termination_reason });

  return (
    <Panel title="Term">
      <DetailList items={items} />
    </Panel>
  );
}

/** Registration, stamp duty and who carries which cost. Hidden when all unset. */
function RegistrationPanel({ lease }: { lease: LeaseDetail }) {
  const hasAny =
    lease.registration_status !== 'not_required' ||
    lease.stamp_duty_paid_by ||
    lease.utilities_paid_by ||
    lease.brokerage_amount != null ||
    lease.parking_slots != null;

  if (!hasAny) return null;

  const items: Array<{ label: string; value: React.ReactNode }> = [
    {
      label: 'Registration',
      value: REGISTRATION_STATUS_LABELS[lease.registration_status],
    },
  ];

  if (lease.registration_number)
    items.push({ label: 'Registration number', value: lease.registration_number });
  if (lease.registration_date)
    items.push({ label: 'Registered on', value: formatDate(lease.registration_date) });
  if (lease.stamp_duty_paid_by)
    items.push({ label: 'Stamp duty paid by', value: PAID_BY_LABELS[lease.stamp_duty_paid_by] });
  if (lease.utilities_paid_by)
    items.push({ label: 'Utilities paid by', value: PAID_BY_LABELS[lease.utilities_paid_by] });
  if (lease.brokerage_amount != null)
    items.push({
      label: 'Brokerage',
      value: `${formatMoney(lease.brokerage_amount)}${
        lease.brokerage_paid_by ? ` · ${PAID_BY_LABELS[lease.brokerage_paid_by]}` : ''
      }`,
    });
  if (lease.parking_slots != null)
    items.push({ label: 'Parking', value: `${lease.parking_slots} slots` });

  return (
    <Panel title="Agreement and costs">
      <DetailList items={items} />
    </Panel>
  );
}

/**
 * The month-by-month electricity record.
 *
 * Rendered only when the lease actually has a rate or a reading on file, so a
 * lease with no sub-meter carries no dead panel. The amounts here are the same
 * ones charged to the tenant — the database derives both from the readings — so
 * this list and the balance above cannot disagree.
 */
function ElectricityPanel({
  leaseId,
  rate,
  readings,
  canRecord,
}: {
  leaseId: string;
  rate: number | null;
  readings: ElectricityReading[];
  canRecord: boolean;
}) {
  if (rate == null && readings.length === 0) return null;

  return (
    <Panel
      title="Electricity"
      description={
        rate != null
          ? `Charged at ${formatMoney(rate)} per unit, on top of rent.`
          : 'Charged on top of rent.'
      }
      padded={false}
      actions={
        canRecord ? (
          <ButtonLink href={`/leases/${leaseId}/record-reading`} variant="secondary" size="sm">
            Record reading
          </ButtonLink>
        ) : undefined
      }
    >
      {readings.length === 0 ? (
        <div className="p-4">
          <EmptyState title="No readings yet">
            Record the meter at the start and end of a month and the charge is worked out and added
            to what the tenant owes.
          </EmptyState>
        </div>
      ) : (
        <>
          <ul className="divide-y divide-line md:hidden">
            {readings.map((reading) => (
              <li key={reading.id} className="px-4 py-3">
                <div className="flex items-start justify-between gap-3">
                  <div className="min-w-0">
                    <p className="font-semibold text-ink">{formatPeriod(reading.period_start)}</p>
                    <p className="numeric mt-0.5 text-sm text-ink-muted">
                      {reading.opening_reading} → {reading.closing_reading} ·{' '}
                      {reading.units_consumed} units
                    </p>
                  </div>
                  <p className="numeric shrink-0 font-semibold text-ink">
                    {formatMoney(reading.amount)}
                  </p>
                </div>
                {reading.note ? (
                  <p className="mt-1 text-sm text-ink-subtle">{reading.note}</p>
                ) : null}
              </li>
            ))}
          </ul>

          <Table className="hidden md:table">
            <thead>
              <Tr>
                <Th>Month</Th>
                <Th align="right">Opening</Th>
                <Th align="right">Closing</Th>
                <Th align="right">Units</Th>
                <Th align="right">Rate</Th>
                <Th align="right">Amount</Th>
              </Tr>
            </thead>
            <tbody>
              {readings.map((reading) => (
                <Tr key={reading.id}>
                  <Td className="whitespace-nowrap font-medium text-ink">
                    {formatPeriod(reading.period_start)}
                    {reading.note ? (
                      <span className="mt-0.5 block text-sm font-normal text-ink-subtle">
                        {reading.note}
                      </span>
                    ) : null}
                  </Td>
                  <Td align="right" className="numeric text-ink-muted">
                    {reading.opening_reading}
                  </Td>
                  <Td align="right" className="numeric text-ink-muted">
                    {reading.closing_reading}
                  </Td>
                  <Td align="right" className="numeric text-ink">
                    {reading.units_consumed}
                  </Td>
                  <Td align="right" className="numeric text-ink-muted">
                    {formatMoney(reading.rate_per_unit)}
                  </Td>
                  <Td align="right" className="numeric font-semibold text-ink">
                    {formatMoney(reading.amount)}
                  </Td>
                </Tr>
              ))}
            </tbody>
          </Table>
        </>
      )}
    </Panel>
  );
}

/**
 * Lease maintenance.
 *
 * Deliberately muted and collapsed: it is the least-used block on the busiest
 * screen, and it must not read as one of the primary actions.
 *
 * Ending a lease and setting its terms belong to whoever runs the property, so a
 * property_manager sees those for their own properties. Adding a back-dated rent
 * period stays owner-only, matching rent_dues_insert.
 *
 * "Add an earlier rent period" exists because leases carry no start date in the
 * data model (Section 5), so the scheduled job only ever generates from the next
 * due day onward. Without this there would be no way to enter the arrears a tenant
 * already owes when the portfolio is first loaded into the system.
 */
function LeaseTools({
  lease,
  isOwnerAdmin,
  onChanged,
}: {
  lease: LeaseDetail;
  isOwnerAdmin: boolean;
  onChanged: () => void;
}) {
  const [open, setOpen] = useState(false);
  const [openBackfill, setOpenBackfill] = useState(false);
  const [month, setMonth] = useState('');
  const [amount, setAmount] = useState(String(lease.rent_amount));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function addRentDue(event: React.FormEvent) {
    event.preventDefault();
    setError(null);

    if (!month) {
      setError('Choose the month this rent was for.');
      return;
    }

    const [yearStr, monthStr] = month.split('-');
    const year = Number(yearStr);
    const monthIndex = Number(monthStr);
    const lastDay = new Date(year, monthIndex, 0).getDate();
    const dueDay = Math.min(lease.due_day, lastDay);

    const pad = (n: number) => String(n).padStart(2, '0');
    const periodStart = `${year}-${pad(monthIndex)}-01`;
    const periodEnd = `${year}-${pad(monthIndex)}-${pad(lastDay)}`;
    const dueDate = `${year}-${pad(monthIndex)}-${pad(dueDay)}`;

    // Number('50,000') is NaN, which reaches the database as null and comes back
    // as a not-null violation quoted at the user. See parseMoney.
    const value = parsePositiveMoney(amount);
    if (value == null) {
      setError('Enter the rent for that month as a number.');
      return;
    }

    setBusy(true);
    const { error: insertError } = await createClient().from('rent_dues').insert({
      lease_id: lease.id,
      period_start: periodStart,
      period_end: periodEnd,
      due_date: dueDate,
      amount: value,
    });

    setBusy(false);
    if (insertError) {
      setError(friendlyDbError(insertError.message));
      return;
    }
    setMonth('');
    setOpenBackfill(false);
    onChanged();
  }

  async function setStatus(status: 'active' | 'ended') {
    /*
     * Ending only — Reopen puts it back, and confirming both directions would
     * teach people to dismiss the dialog unread.
     *
     * Reversible is not the same as harmless. Ending a lease stops next month's
     * rent being raised against it and frees the unit to take another
     * agreement, and this is a full-width danger button under a disclosure whose
     * other control is "Add an earlier rent period" — nothing on it says which
     * tenant it belongs to. Naming them is what makes an ended lease a decision
     * rather than something noticed a month later, when the rent did not appear.
     */
    /*
     * Ending records WHEN, not just that.
     *
     * This used to update `status` alone, so a lease could be ended with no
     * end_date at all — and end_date is what get_expiring_soon reads for notice
     * periods, what the unit's history shows, and the only record of when the
     * tenancy actually stopped. "Ended, at some point" is not an answer anyone
     * can work from a year later.
     *
     * Today unless the recorded end is already in the past, which somebody set
     * deliberately, and never before the start date — leases_term_chk refuses
     * that, and a lease ended before it began is a data-entry slip, not a state.
     * The date is editable afterwards on the lease edit screen, which is where a
     * retrospective correction belongs.
     */
    let endDate: string | null = null;
    if (status === 'ended') {
      const today = todayISO();
      const alreadyPast = lease.end_date != null && lease.end_date < today;
      endDate = alreadyPast
        ? lease.end_date
        : lease.start_date && today < lease.start_date
          ? lease.start_date
          : today;

      const confirmed = window.confirm(
        `Mark ${lease.tenants?.name ?? 'this tenant'}'s lease on ${lease.units?.label ?? 'this unit'} as ended on ${formatDate(endDate)}? No further rent will be raised against it. You can reopen it here afterwards, or correct the date on Edit.`,
      );
      if (!confirmed) return;
    }

    setError(null);
    setBusy(true);
    const { error: updateError } = await createClient()
      .from('leases')
      /*
       * Reopening CLEARS the end date. Sending `{ status }` alone left the date
       * the lease was ended on, and generation skips every month after
       * `end_date` — so a reopened agreement was billed nothing, ever again,
       * with no follow-up and no unbilled banner, because the health check
       * applies the same filter. Silent, permanent, and on the exact flow the
       * confirm dialog above promotes ("You can reopen it here afterwards").
       *
       * Cleared rather than guessed at: the term's real end is a fact somebody
       * has to supply, and the edit screen is where a date belongs. An open
       * end date bills correctly in the meantime, which a stale one does not.
       */
      .update(status === 'ended' ? { status, end_date: endDate } : { status, end_date: null })
      .eq('id', lease.id);

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    onChanged();
  }

  return (
    <Card tone="muted" className="px-4 py-3 md:px-5">
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        aria-expanded={open}
        aria-controls="owner-tools"
        className="flex min-h-11 w-full items-center justify-between gap-3 rounded-control text-left md:min-h-0"
      >
        <span>
          <span className="block text-sm font-semibold text-ink-muted">Lease tools</span>
          <span className="block text-xs text-ink-subtle">
            Ending a lease and correcting its history.
          </span>
        </span>
        <span aria-hidden className="text-sm text-ink-subtle">
          {open ? '−' : '+'}
        </span>
      </button>

      {open ? (
        <div id="owner-tools" className="mt-3 space-y-2 border-t border-line pt-3">
          {error ? <ErrorNote>{error}</ErrorNote> : null}

          {!isOwnerAdmin ? null : openBackfill ? (
            <form onSubmit={addRentDue} className="space-y-3">
              <Field label="Which month is this rent for?" required>
                <TextInput
                  type="month"
                  value={month}
                  max={todayISO().slice(0, 7)}
                  onChange={(e) => setMonth(e.target.value)}
                  required
                />
              </Field>
              <Field label="Rent for that month" required>
                <TextInput
                  inputMode="decimal"
                  value={amount}
                  onChange={(e) => setAmount(e.target.value)}
                  required
                />
              </Field>
              {month ? (
                <p className="text-sm text-ink-muted">
                  Adds rent for {formatPeriod(`${month}-01`)}, due on the {ordinal(lease.due_day)}.
                </p>
              ) : null}
              <div className="flex gap-2">
                <Button type="submit" size="sm" disabled={busy}>
                  {busy ? 'Saving…' : 'Add rent period'}
                </Button>
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  onClick={() => setOpenBackfill(false)}
                >
                  Cancel
                </Button>
              </div>
            </form>
          ) : (
            <Button variant="secondary" size="sm" full onClick={() => setOpenBackfill(true)}>
              Add an earlier rent period
            </Button>
          )}

          {lease.status === 'active' ? (
            <Button
              variant="danger"
              size="sm"
              full
              disabled={busy}
              onClick={() => void setStatus('ended')}
            >
              Mark lease as ended
            </Button>
          ) : (
            <Button
              variant="secondary"
              size="sm"
              full
              disabled={busy}
              onClick={() => void setStatus('active')}
            >
              Reopen this lease
            </Button>
          )}
        </div>
      ) : null}
    </Card>
  );
}
