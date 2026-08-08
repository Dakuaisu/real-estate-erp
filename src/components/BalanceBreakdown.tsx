import { Badge, SuccessNote, Table, Td, Th, Tr } from '@/components/ui';
import { formatDate, formatMoney, formatPeriod } from '@/lib/format';
import { DUE_KIND_LABELS, type LeaseBalance, type LeaseBalancePeriod } from '@/lib/types';

/**
 * What a line is for, and — for electricity — how the figure was reached.
 *
 * Deliberately short. This sits under the month in a narrow column, and the
 * meter numbers themselves are one line away in the Electricity panel on the
 * lease, so repeating them here only costs three extra wrapped lines per row.
 * Rent needs no explanation at all: the figure is the agreed rent.
 */
function lineDetail(period: LeaseBalancePeriod): string {
  // A charge is only meaningful under its own name. "Charge" tells a tenant
  // querying their bill nothing at all.
  if (period.kind === 'charge') return period.label ?? DUE_KIND_LABELS.charge;
  if (period.kind !== 'electricity') return DUE_KIND_LABELS[period.kind] ?? 'Rent';

  const units = period.units_consumed;
  const rate = period.rate_per_unit;
  if (units == null || rate == null) return DUE_KIND_LABELS.electricity;

  return `Electricity · ${units} units at ${formatMoney(rate)}`;
}

/**
 * Per-period drill-down from get_lease_balance() (Build Spec Section 7.3).
 *
 * This exists so staff can explain the number rather than just show a lump sum
 * when a tenant disputes what they owe. Every figure comes straight from the FIFO
 * walk in the database — nothing is recomputed in the browser.
 *
 * A ledger reads best as columns, so from the tablet breakpoint up this is a real
 * table with a totals row. Below that it becomes stacked rows, because five
 * columns at 375px is unreadable.
 */
export function BalanceBreakdown({
  balance,
  /**
   * Draw a border around the table. Off when the parent Panel already provides
   * one — nesting two containers squeezes the columns and reads as a mistake.
   */
  bordered = false,
}: {
  balance: LeaseBalance;
  bordered?: boolean;
}) {
  if (balance.periods.length === 0) {
    return (
      <p className="rounded-control border border-line bg-sunken px-3 py-2.5 text-sm text-ink-muted">
        No rent periods have been created for this lease yet.
      </p>
    );
  }

  const omitted = balance.periods_omitted ?? 0;

  return (
    <div className="space-y-3">
      {/*
        A long tenancy accumulates more ledger rows than anyone reads, so the
        server sends the recent end. Saying so matters: a total that does not
        obviously add up from the rows above it reads as a bug.
      */}
      {omitted > 0 ? (
        <p className="rounded-control border border-line bg-sunken px-3 py-2 text-sm text-ink-muted">
          Showing the most recent {balance.periods.length} months. {omitted} earlier{' '}
          {omitted === 1 ? 'entry is' : 'entries are'} not shown, but the total below still
          includes {omitted === 1 ? 'it' : 'them'}.
        </p>
      ) : null}

      {/* Mobile: one block per month. */}
      <ul className="space-y-2 md:hidden">
        {balance.periods.map((period) => (
          <PeriodRow key={period.rent_due_id} period={period} />
        ))}
        <li className="flex items-center justify-between rounded-control bg-sunken px-3 py-3">
          <span className="text-sm font-semibold text-ink-muted">Total still due</span>
          <span className="numeric text-base font-semibold text-ink">
            {formatMoney(balance.total_outstanding)}
          </span>
        </li>
      </ul>

      {/* Tablet and up: ledger table. */}
      <div
        className={`hidden md:block ${
          bordered ? 'overflow-hidden rounded-panel border border-line bg-surface' : ''
        }`}
      >
        <Table>
          <thead>
            <Tr>
              {/* Without a floor the month column is squeezed by the five numeric
                  columns and the electricity sub-label wraps to four lines. */}
              <Th className="min-w-[9.5rem]">Month</Th>
              <Th className="whitespace-nowrap">Was due</Th>
              <Th align="right">Rent</Th>
              <Th align="right">Received</Th>
              <Th align="right">Still due</Th>
              <Th>Status</Th>
            </Tr>
          </thead>
          <tbody>
            {balance.periods.map((period) => (
              <Tr key={period.rent_due_id}>
                <Td className="font-medium text-ink">
                  <span className="block whitespace-nowrap">{formatPeriod(period.period_start)}</span>
                  <span className="mt-0.5 block text-sm font-normal text-ink-subtle">
                    {lineDetail(period)}
                  </span>
                </Td>
                <Td className="numeric whitespace-nowrap text-ink-muted">{formatDate(period.due_date)}</Td>
                <Td align="right" className="numeric text-ink">
                  {formatMoney(period.amount)}
                </Td>
                <Td align="right" className="numeric text-ink-muted">
                  {period.covered > 0 ? formatMoney(period.covered) : '—'}
                </Td>
                <Td
                  align="right"
                  className={`numeric font-semibold ${
                    period.outstanding > 0 ? 'text-critical' : 'text-ink-subtle'
                  }`}
                >
                  {formatMoney(period.outstanding)}
                </Td>
                <Td>
                  <StatusBadge period={period} compact />
                </Td>
              </Tr>
            ))}
          </tbody>
          <tfoot>
            <tr className="bg-sunken">
              <Td colSpan={4} className="border-b-0 font-semibold text-ink-muted">
                Total still due
              </Td>
              <Td align="right" className="numeric border-b-0 text-base font-semibold text-ink">
                {formatMoney(balance.total_outstanding)}
              </Td>
              <Td className="border-b-0" />
            </tr>
          </tfoot>
        </Table>
      </div>

      {balance.credit > 0 ? (
        <SuccessNote>
          <span className="font-semibold">{formatMoney(balance.credit)} paid in advance.</span> It
          will be used automatically against next month&apos;s rent — nothing to do.
        </SuccessNote>
      ) : null}
    </div>
  );
}

function PeriodRow({ period }: { period: LeaseBalancePeriod }) {
  return (
    <li className="rounded-control border border-line px-3 py-3">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <p className="font-semibold text-ink">
            {period.kind === 'charge'
              ? (period.label ?? 'Charge')
              : period.kind === 'electricity'
                ? 'Electricity'
                : 'Rent'}{' '}
            for {formatPeriod(period.period_start)}
          </p>
          <p className="numeric mt-0.5 text-sm text-ink-subtle">
            Was due {formatDate(period.due_date)}
          </p>
        </div>
        <StatusBadge period={period} />
      </div>

      <dl className="mt-2 space-y-1 text-sm">
        <Line
          label={
            period.kind === 'electricity'
              ? 'Electricity for the month'
              : period.kind === 'charge'
                ? 'Charged for the month'
                : 'Rent for the month'
          }
          value={formatMoney(period.amount)}
        />
        {period.kind === 'electricity' &&
        period.units_consumed != null &&
        period.rate_per_unit != null ? (
          <Line
            label="How it was worked out"
            value={`${period.units_consumed} units × ${formatMoney(period.rate_per_unit)}`}
          />
        ) : null}
        {period.covered > 0 ? <Line label="Received" value={formatMoney(period.covered)} /> : null}
        <Line
          label="Still due"
          value={formatMoney(period.outstanding)}
          strong={period.outstanding > 0}
        />
      </dl>
    </li>
  );
}

function Line({ label, value, strong }: { label: string; value: string; strong?: boolean }) {
  return (
    <div className="flex justify-between gap-4">
      <dt className="text-ink-muted">{label}</dt>
      <dd className={`numeric ${strong ? 'font-semibold text-critical' : 'font-medium text-ink'}`}>
        {value}
      </dd>
    </div>
  );
}

/**
 * `compact` drops the "· overdue" suffix, for the table where the Status column is
 * narrow and the red "Still due" figure already says the month is late.
 */
function StatusBadge({
  period,
  compact = false,
}: {
  period: LeaseBalancePeriod;
  compact?: boolean;
}) {
  if (period.status === 'paid') return <Badge tone="paid">Fully paid</Badge>;
  if (period.status === 'partially_paid') {
    return (
      <Badge tone="partial">
        {period.overdue && !compact ? 'Part paid · overdue' : 'Part paid'}
      </Badge>
    );
  }
  return period.overdue ? (
    <Badge tone="overdue">Overdue</Badge>
  ) : (
    <Badge tone="neutral">Not due yet</Badge>
  );
}
