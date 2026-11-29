'use client';

import Link from 'next/link';
import { useRouter } from 'next/navigation';
import { useQuery } from '@tanstack/react-query';
import { useState } from 'react';
import { useCanLogPayments } from '@/components/AppShell';
import { BalanceBreakdown } from '@/components/BalanceBreakdown';
import { MarkRentReceived, RentTickAnnouncement } from '@/components/MarkRentReceived';
import { RentGenerationNotice, useRentGenerationHealth } from '@/components/RentGenerationNotice';
import { WhatsAppLink } from '@/components/WhatsAppButton';
import { SkeletonList } from '@/components/skeletons';
import {
Badge,
  Button,
  ButtonLink,
  Card,
  EmptyState,
  ErrorState,
  InlineLink,
  Loading,
  MetaStats,
  PageHeader,
  Panel,
  Table,
  Td,
  Th,
  Tr,
  TruncationNote,
} from '@/components/ui';
import { owedSummary, startChase } from '@/lib/chase';
import { formatDate, formatLateness, formatMoney } from '@/lib/format';
import { formatIndianPhone } from '@/lib/phone';
import { LIST_LIMIT, isTruncated, keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import type { FollowUpRow, LeaseBalance } from '@/lib/types';

/**
 * "Follow up today" — the home screen (Build Spec Section 7.3).
 *
 * Computed live from current data on every load: the get_follow_up_today() RPC
 * derives outstanding balances at query time. Nothing here depends on a
 * background job having run, and no balance is read from a stored column.
 *
 * Desktop gets a record table: one line per tenant, amount right-aligned in a
 * column you can scan down, actions in place. Mobile gets a card list with the two
 * actions that matter under the thumb. Same data, same RPC, two layouts.
 */
export default function FollowUpTodayPage() {
  const router = useRouter();
  const [openLease, setOpenLease] = useState<string | null>(null);
  /*
   * The last rent month ticked, for the live region below the header. Owned by
   * this page rather than the row: ticking a tenant's last outstanding month
   * drops them from this list, so the control that would have reported success
   * has unmounted by the time there is anything to say.
   */
  const [ticked, setTicked] = useState<string | null>(null);

  const { data, error, isPending, isFetching, refetch } = useQuery({
    queryKey: keys.followUp,
    queryFn: () => rpc<FollowUpRow[]>('get_follow_up_today', undefined, { limit: LIST_LIMIT }),
  });

  /*
   * Held until the health check has answered, so the notice below cannot appear
   * a moment after the list and shove it down the screen. That was the app's
   * largest layout shift and it was on this page.
   *
   * isLoading, not isPending: the query is disabled for anybody who is not an
   * owner, and a disabled query stays pending for ever. isLoading is
   * pending-and-actually-fetching, so a manager waits for nothing.
   *
   * It costs an owner almost nothing — 4.6 ms against 55 ms for the list itself
   * on the bench portfolio, and it is cached for five minutes after that.
   */
  const health = useRentGenerationHealth();
  const waiting = isPending || health.isLoading;

  const rows = data ?? [];
  const partial = isTruncated(rows);
  const refreshing = isFetching && !isPending;
  const total = (rows ?? []).reduce((sum, row) => sum + Number(row.total_outstanding), 0);
  /*
   * How many tenancies owe rent, counted separately from the money.
   *
   * The headline figure above is electricity and charges only. Presenting it as
   * "the amount outstanding" without this would tell the owner the portfolio is
   * owed a fraction of what it is actually owed — the rent is simply not a
   * number this system holds any more.
   */
  const rentBehind = (rows ?? []).filter((row) => (row.unpaid_rent_months?.length ?? 0) > 0).length;

  return (
    <>
      <PageHeader
        title="Follow up today"
        subtitle="Tenants with rent due that needs chasing, worked out fresh each time you open this page."
        actions={
          <div className="flex items-center gap-2">
            {/*
              Queues everybody currently listed, in the order shown — which is
              already sorted by urgency, so the most overdue is chased first.
              Nothing is written anywhere; see lib/chase.ts.
            */}
            {rows.length > 0 ? (
              <Button
                variant="whatsapp"
                size="sm"
                onClick={() => {
                  startChase(rows.map((r) => r.lease_id));
                  router.push('/chase');
                }}
              >
                Chase all {rows.length}
              </Button>
            ) : null}
            <Button
              variant="secondary"
              size="sm"
              disabled={refreshing}
              onClick={() => void refetch()}
            >
              {refreshing ? 'Refreshing…' : 'Refresh'}
            </Button>
          </div>
        }
        meta={
          rows.length > 0 ? (
            <MetaStats
              items={[
                { label: 'To follow up', value: rows.length },
                /*
                  "Charges due" rather than "Due in total", because that is what
                  it now is: electricity and charges. Rent has no figure in this
                  system, so it is counted beside the money rather than added to
                  it — labelling utilities alone as the total would understate
                  the portfolio by the whole rent book.
                */
                { label: 'Charges due', value: formatMoney(total) },
                ...(rentBehind > 0
                  ? [{ label: 'Owing rent', value: `${rentBehind} ${rentBehind === 1 ? 'tenancy' : 'tenancies'}` }]
                  : []),
              ]}
            />
          ) : undefined
        }
      />

      {/*
        * Above the list, because "nobody is in arrears" and "nobody has been
        * billed" look identical below it. See RentGenerationNotice — it draws
        * nothing at all unless something is actually wrong, and nothing ever
        * for a manager or an accountant.
        */}
      <RentGenerationNotice />

      <RentTickAnnouncement month={ticked} />

      {partial ? <TruncationNote noun="tenants to follow up with" limit={LIST_LIMIT} /> : null}

      {error ? (
        <ErrorState title="Could not load the follow-up list">
          {/*
          * Not friendlyDbError(...) — lib/rpc.ts already mapped this before it
          * threw, and mapping a mapped message destroys it: 22 of the 23
          * sentences friendlyDbError can produce match none of its own
          * branches and fall through to "Something went wrong (ref …)".
          * The one that matters most here is the dropped signal —
          * "Could not reach the server. Check your connection and try again."
          * is exactly what a manager on 4G needs to see, and it was the thing
          * being thrown away.
          */}
          {error.message}
          <div className="mt-4">
            <Button variant="secondary" size="sm" onClick={() => void refetch()}>
              Try again
            </Button>
          </div>
        </ErrorState>
      ) : waiting ? (
        <SkeletonList rows={5} columns={5} label="Working out who to follow up with" />
      ) : rows.length === 0 ? (
        <EmptyState title="All clear">
          Nobody has rent due that needs chasing today. This list is recalculated every time you open
          it, so check back later.
        </EmptyState>
      ) : (
        <>
          {/* Mobile and tablet: action-first cards. */}
          <ul className="space-y-3 lg:hidden">
            {rows.map((row) => (
              <FollowUpCard
                key={row.lease_id}
                row={row}
                open={openLease === row.lease_id}
                onToggle={() => setOpenLease(openLease === row.lease_id ? null : row.lease_id)}
                onTicked={setTicked}
              />
            ))}
          </ul>

          {/* Desktop: record table. */}
          <Panel padded={false} className="hidden lg:block">
            <Table>
              <thead>
                <Tr>
                  <Th>Tenant</Th>
                  <Th>Property</Th>
                  <Th>Status</Th>
                  <Th align="right">Amount due</Th>
                  <Th align="right">
                    <span className="sr-only">Actions</span>
                  </Th>
                </Tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <FollowUpTableRow
                    key={row.lease_id}
                    row={row}
                    open={openLease === row.lease_id}
                    onToggle={() => setOpenLease(openLease === row.lease_id ? null : row.lease_id)}
                    onTicked={setTicked}
                  />
                ))}
              </tbody>
            </Table>
          </Panel>
        </>
      )}
    </>
  );
}

/* ---------------------------------------------------------------------------
 * Shared row pieces, so the two layouts cannot drift apart
 * ------------------------------------------------------------------------ */

function StatusChip({ row }: { row: FollowUpRow }) {
  if (row.reason === 'expected_date_missed') {
    return <Badge tone="overdue">Said {formatDate(row.expected_payment_date)}</Badge>;
  }
  if (row.reason === 'expected_date_today') {
    return <Badge tone="partial">Expected today</Badge>;
  }
  return <Badge tone="overdue">{formatLateness(row.days_late)}</Badge>;
}

function reminderContext(row: FollowUpRow) {
  return {
    tenantName: row.tenant_name,
    tenantPhone: row.tenant_phone,
    propertyName: row.property_name,
    unitLabel: row.unit_label,
    totalOutstanding: Number(row.total_outstanding),
    // The same figure split by when it was raised, so the message can say what
    // is this month's and what is genuinely behind.
    currentMonthDue: Number(row.current_month_due),
    arrearsDue: Number(row.arrears_due),
    // Named, never priced — the tenant knows their own rent.
    unpaidRentMonths: row.unpaid_rent_months ?? [],
    oldestUnpaidDueDate: row.oldest_unpaid_due_date,
    expectedPaymentDate: row.expected_payment_date,
  };
}

/**
 * The per-period breakdown, fetched only when a row is expanded.
 *
 * `enabled` is what keeps this to one request per expansion rather than one per
 * row on the page. Because it is cached under the lease's key, collapsing and
 * re-expanding — or coming back to this screen — costs nothing, and logging a
 * payment against that lease invalidates it along with everything else.
 */
function Breakdown({ leaseId, open }: { leaseId: string; open: boolean }) {
  const { data, isPending, isError } = useQuery({
    queryKey: [...keys.lease(leaseId), 'balance'],
    queryFn: () => rpc<LeaseBalance | null>('get_lease_balance', { p_lease_id: leaseId }),
    enabled: open,
  });

  if (isPending) return <Loading label="Loading the breakdown…" />;
  if (isError || !data) {
    return <ErrorState title="Could not load the breakdown">Please try again in a moment.</ErrorState>;
  }
  return <BalanceBreakdown balance={data} bordered />;
}

/* ---------------------------------------------------------------------------
 * Desktop row
 * ------------------------------------------------------------------------ */

function FollowUpTableRow({
  row,
  open,
  onToggle,
  onTicked,
}: {
  row: FollowUpRow;
  open: boolean;
  onToggle: () => void;
  onTicked: (month: string) => void;
}) {
  const canLogPayments = useCanLogPayments();
  const owed = owedSummary(Number(row.total_outstanding), row.unpaid_rent_months);

  return (
    <>
      <Tr interactive className={open ? 'bg-sunken' : ''}>
        <Td>
          <InlineLink href={`/tenants/${row.tenant_id}`} className="text-[0.9375rem] text-ink">
            {row.tenant_name}
          </InlineLink>
          <a
            href={`tel:${row.tenant_phone}`}
            className="numeric mt-0.5 block rounded-sm text-sm text-ink-muted hover:text-ink"
          >
            {formatIndianPhone(row.tenant_phone)}
          </a>
        </Td>

        <Td>
          <span className="block text-[0.9375rem] text-ink">{row.unit_label}</span>
          <Link
            href={`/properties/${row.property_id}`}
            className="mt-0.5 block rounded-sm text-sm text-ink-muted hover:text-ink hover:underline"
          >
            {row.property_name}
          </Link>
        </Td>

        <Td>
          <div className="flex flex-wrap items-center gap-1.5">
            <StatusChip row={row} />
            {row.lease_status === 'ended' ? <Badge tone="neutral">Lease ended</Badge> : null}
          </div>
        </Td>

        <Td align="right">
          {/*
            Money and months, never summed. total_outstanding is electricity and
            charges only since 20260822000800, so printing it alone would read
            ₹0.00 against a tenant months behind on rent.
          */}
          <span className="flex flex-col items-end gap-0.5">
            {owed.money > 0 ? (
              <span className="numeric text-base font-semibold text-critical">
                {formatMoney(owed.money)}
              </span>
            ) : null}
            {owed.rentLabel ? (
              <span className="text-sm font-medium text-critical">{owed.rentLabel}</span>
            ) : null}
          </span>
        </Td>

        <Td align="right">
          {/* flex-wrap: four controls on a narrow laptop would otherwise push the
              breakdown toggle out of the cell rather than dropping to a line. */}
          <div className="flex flex-wrap items-center justify-end gap-2">
            <WhatsAppLink context={reminderContext(row)} size="sm" />
            {/*
              The reason this screen exists is to be worked down, and "they've
              paid the rent" was the one outcome that sent you somewhere else to
              record it. It ticks the oldest outstanding month; see the component.
            */}
            <MarkRentReceived
              leaseId={row.lease_id}
              months={row.unpaid_rent_months}
              size="sm"
              onDone={onTicked}
            />
            {canLogPayments ? (
              <ButtonLink href={`/leases/${row.lease_id}/log-payment`} size="sm">
                Log payment
              </ButtonLink>
            ) : null}
            <Button
              variant="ghost"
              size="sm"
              onClick={onToggle}
              aria-expanded={open}
              aria-controls={`breakdown-${row.lease_id}`}
            >
              {open ? 'Hide' : 'Breakdown'}
            </Button>
          </div>
        </Td>
      </Tr>

      {open ? (
        <tr id={`breakdown-${row.lease_id}`} className="bg-sunken">
          <Td colSpan={5} className="px-5 py-4">
            <div className="grid grid-cols-1 gap-4 xl:grid-cols-[minmax(0,1fr)_16rem] xl:items-start">
              <Breakdown leaseId={row.lease_id} open={open} />
              <div className="text-sm text-ink-muted">
                <p>
                  This is what the tenant owes, month by month, oldest first — so you can explain the
                  figure rather than just quote it.
                </p>
                <ButtonLink
                  href={`/leases/${row.lease_id}`}
                  variant="secondary"
                  size="sm"
                  className="mt-3"
                >
                  Open full lease record
                </ButtonLink>
              </div>
            </div>
          </Td>
        </tr>
      ) : null}
    </>
  );
}

/* ---------------------------------------------------------------------------
 * Mobile card
 * ------------------------------------------------------------------------ */

function FollowUpCard({
  row,
  open,
  onToggle,
  onTicked,
}: {
  row: FollowUpRow;
  open: boolean;
  onToggle: () => void;
  onTicked: (month: string) => void;
}) {
  const canLogPayments = useCanLogPayments();
  const owed = owedSummary(Number(row.total_outstanding), row.unpaid_rent_months);

  return (
    <Card as="li" className="p-4">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <Link
            href={`/tenants/${row.tenant_id}`}
            className="block truncate rounded-sm text-base font-semibold text-ink"
          >
            {row.tenant_name}
          </Link>
          <p className="mt-0.5 truncate text-sm text-ink-muted">
            {row.unit_label} · {row.property_name}
          </p>
        </div>
        <div className="shrink-0 text-right">
          {owed.money > 0 ? (
            <p className="numeric text-lg font-semibold text-critical">{formatMoney(owed.money)}</p>
          ) : null}
          {owed.rentLabel ? (
            <p className="text-base font-semibold text-critical">{owed.rentLabel}</p>
          ) : null}
          <p className="text-xs text-ink-subtle">due</p>
        </div>
      </div>

      <div className="mt-2.5 flex flex-wrap items-center gap-1.5">
        <StatusChip row={row} />
        {row.lease_status === 'ended' ? <Badge tone="neutral">Lease ended</Badge> : null}
      </div>

      {/* The two actions a manager actually needs, side by side and thumb-sized. */}
      <div className="mt-3 grid grid-cols-2 gap-2">
        <WhatsAppLink context={reminderContext(row)} full />
        {canLogPayments ? (
          <ButtonLink href={`/leases/${row.lease_id}/log-payment`} full>
            Log payment
          </ButtonLink>
        ) : (
          <ButtonLink href={`/leases/${row.lease_id}`} variant="secondary" full>
            Open lease
          </ButtonLink>
        )}
      </div>

      {/*
        On its own line rather than in the grid above: it is the action that
        finishes with this tenant, and pairing it with Log payment in a two-up
        would put "they paid the rent" and "they paid some money" a thumb-width
        apart on a phone, which is exactly the mis-tap worth designing out.
      */}
      <div className="mt-2">
        <MarkRentReceived
          leaseId={row.lease_id}
          months={row.unpaid_rent_months}
          full
          onDone={onTicked}
        />
      </div>

      <div className="mt-2 flex items-center gap-2">
        <a
          href={`tel:${row.tenant_phone}`}
          className="inline-flex min-h-11 flex-1 items-center justify-center rounded-control border border-line bg-surface px-3 text-sm font-medium text-ink"
        >
          Call
        </a>
        <Button
          variant="ghost"
          className="flex-1"
          onClick={onToggle}
          aria-expanded={open}
          aria-controls={`m-breakdown-${row.lease_id}`}
        >
          {open ? 'Hide' : 'Why this?'}
        </Button>
      </div>

      {open ? (
        <div id={`m-breakdown-${row.lease_id}`} className="mt-3 border-t border-line pt-3">
          <Breakdown leaseId={row.lease_id} open={open} />
          <ButtonLink
            href={`/leases/${row.lease_id}`}
            variant="secondary"
            full
            className="mt-3"
          >
            Open full lease record
          </ButtonLink>
        </div>
      ) : null}
    </Card>
  );
}
