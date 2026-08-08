'use client';

import Link from 'next/link';
import { usePathname, useRouter, useSearchParams } from 'next/navigation';
import { useQuery } from '@tanstack/react-query';
import { useCallback, useMemo } from 'react';
import { SkeletonList } from '@/components/skeletons';
import {
Badge,
  Button,
  ButtonLink,
  Card,
  EmptyState,
  ErrorState,
  FilterBar,
  FilterSelect,
  FilterSummary,
  MetaStats,
  PageHeader,
  Panel,
  Table,
  Td,
  Th,
  ToggleChip,
  Tr,
  TruncationNote,
} from '@/components/ui';
import { formatDate } from '@/lib/format';
import { LIST_LIMIT, STALE, isTruncated, keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import type { ExpiringKind, ExpiringRow } from '@/lib/types';

const KIND_LABELS: Record<ExpiringKind, string> = {
  lease_expiry: 'Agreement expiring',
  notice_ending: 'Notice ending',
  registration_pending: 'Not registered',
  document_expiry: 'Document expiring',
};

/** Built once — see the note on the options helpers in lib/types.ts. */
const KIND_OPTIONS = Object.freeze(Object.entries(KIND_LABELS) as [ExpiringKind, string][]);

/**
 * The windows this screen offers — and, since ?days= arrives from the address
 * bar, the only values it is allowed to hold. Rendered from the same list it is
 * validated against so the two cannot drift apart.
 *
 * Validation is not decoration here: this number goes into Number() and from
 * there into both the query key and get_expiring_soon(). `?days=soon` would send
 * the database a NaN and put a permanent error where the list should be.
 */
const DAY_OPTIONS = Object.freeze([
  ['30', '30 days'],
  ['60', '60 days'],
  ['90', '90 days'],
  ['180', '6 months'],
] as [string, string][]);

const DEFAULT_DAYS = '60';

/**
 * "1 day", "12 days" — the count with its noun agreeing.
 *
 * formatLateness() in lib/format.ts already gets the singular right, but its
 * words belong to a payment: everything it returns ends in "late", and on this
 * screen almost nothing is. A registration due next week is not late, and the
 * badge for it carries no suffix at all — the past case adds its own ("… past").
 * So only the counting is shared, and it is done here.
 */
function dayCount(n: number): string {
  return `${n} ${n === 1 ? 'day' : 'days'}`;
}

/**
 * Coming up — agreements expiring, notice periods ending, registrations
 * outstanding and documents about to lapse.
 *
 * A lock-in ending is deliberately not here. Everything on this screen is
 * something somebody has to DO before a date passes; a lock-in simply stops
 * binding, and nobody acts on the day. The term is still on the lease page,
 * where somebody reading the agreement can see it.
 *
 * Computed live on every load from get_expiring_soon(), exactly like the
 * follow-up list and for the same reason: nothing here depends on a background
 * job having run. It is also not a reminder cycle — no message is sent to
 * anybody. It is a query this screen runs when somebody opens it.
 *
 * Things that have already lapsed stay on the list with a negative countdown.
 * A registration that was due three weeks ago is more urgent than one due next
 * month, not less, and dropping it the moment it went past would quietly hide
 * exactly the items that need doing.
 */
export default function UpcomingPage() {
  const router = useRouter();
  const pathname = usePathname();
  const searchParams = useSearchParams();

  // Filters in the URL, replace rather than push, defaults left out entirely.
  // The reasoning is written out once on the tenant list — see
  // src/app/(app)/tenants/page.tsx. There is no search box on this screen, so
  // every control here reads straight from the URL and nothing is mirrored.
  const setFilters = useCallback(
    (changes: Record<string, string | null>) => {
      const params = new URLSearchParams(searchParams.toString());
      for (const [key, value] of Object.entries(changes)) {
        if (value === null) params.delete(key);
        else params.set(key, value);
      }
      const qs = params.toString();
      router.replace(qs ? `${pathname}?${qs}` : pathname, { scroll: false });
    },
    [router, pathname, searchParams],
  );

  // Anything the dropdowns do not offer is treated as unset — see DAY_OPTIONS.
  const requestedDays = searchParams.get('days') ?? DEFAULT_DAYS;
  const days = DAY_OPTIONS.some(([value]) => value === requestedDays)
    ? requestedDays
    : DEFAULT_DAYS;

  // Checked against the option list rather than with `in KIND_LABELS`, which
  // walks the prototype chain: `?kind=toString` would have passed and then
  // matched no row, leaving a list that is empty for no stated reason.
  const requestedKind = searchParams.get('kind') ?? 'all';
  const kind = KIND_OPTIONS.some(([value]) => value === requestedKind) ? requestedKind : 'all';

  const overdueOnly = searchParams.get('overdue') === '1';

  // The window is part of the key, so switching between 30 and 90 days and back
  // is instant after the first look at each.
  const { data, error, isPending, refetch } = useQuery({
    queryKey: keys.upcoming(Number(days)),
    // Expiries move once a day at most.
    staleTime: STALE.slow,
    queryFn: () =>
      rpc<ExpiringRow[]>('get_expiring_soon', { p_within_days: Number(days) }, { limit: LIST_LIMIT }),
  });

  const all = useMemo(() => data ?? [], [data]);
  const partial = isTruncated(all);
  const overdueCount = all.filter((r) => (r.days_remaining ?? 0) < 0).length;

  const filtered = all.filter((row) => {
    if (overdueOnly && (row.days_remaining ?? 0) >= 0) return false;
    if (kind !== 'all' && row.kind !== kind) return false;
    return true;
  });

  /*
   * Which controls are hiding rows, and one way back out of all of them.
   *
   * "Looking ahead" is deliberately not one: it decides what is FETCHED rather
   * than what is dropped from it, it is always on screen showing its own value,
   * and 30 days turning up nothing is an answer rather than a filter to clear.
   * Type and Already past are, and Already past is why this is here at all — its
   * chip is only drawn when something IS already past, so ?overdue=1 on a
   * portfolio with nothing overdue excluded every row, printed "Nothing coming
   * up" as though the portfolio were clear, and left no control anywhere on the
   * page to switch it back off.
   */
  const isFiltered = kind !== 'all' || overdueOnly;

  function resetFilters() {
    setFilters({ kind: null, overdue: null });
  }

  return (
    <>
      <PageHeader
        title="Coming up"
        subtitle="Agreements, notice periods, registrations and documents that need attention before they lapse."
        meta={
          all.length > 0 ? (
            <MetaStats
              items={[
                { label: 'To deal with', value: all.length },
                { label: 'Already past', value: overdueCount },
              ]}
            />
          ) : undefined
        }
      />

      <FilterBar>
        <FilterSelect
          label="Looking ahead"
          value={days}
          onChange={(value) => setFilters({ days: value === DEFAULT_DAYS ? null : value })}
        >
          {DAY_OPTIONS.map(([value, label]) => (
            <option key={value} value={value}>
              {label}
            </option>
          ))}
        </FilterSelect>

        <FilterSelect
          label="Type"
          value={kind}
          onChange={(value) => setFilters({ kind: value === 'all' ? null : value })}
        >
          <option value="all">All</option>
          {KIND_OPTIONS.map(([value, label]) => (
            <option key={value} value={value}>
              {label}
            </option>
          ))}
        </FilterSelect>

        {overdueCount > 0 ? (
          <ToggleChip
            active={overdueOnly}
            onClick={() => setFilters({ overdue: overdueOnly ? null : '1' })}
          >
            Already past ({overdueCount})
          </ToggleChip>
        ) : null}

        {/*
          Held back until the query has answered. The rest of this bar is drawn
          from the URL and is honest at any time, but a summary is a count, and
          before the first load and after a failed one the only counts available
          are zeros — "No items" beside a list that could not be loaded is the
          same false claim the list headers were making. See the subtitle note on
          the property list.
        */}
        <FilterSummary
          active={isFiltered && !isPending && !error}
          shown={filtered.length}
          total={all.length}
          noun="items"
          onReset={resetFilters}
        />
      </FilterBar>

      {partial ? <TruncationNote noun="items" limit={LIST_LIMIT} /> : null}

      {error ? (
        <ErrorState title="Could not load the list">
          {error.message}
          <div className="mt-4">
            <Button variant="secondary" size="sm" onClick={() => void refetch()}>
              Try again
            </Button>
          </div>
        </ErrorState>
      ) : isPending ? (
        <SkeletonList rows={5} columns={4} label="Working out what is coming up" />
      ) : filtered.length === 0 ? (
        /*
         * An empty list because of the filters, and an empty list because there
         * is genuinely nothing to do, are opposite pieces of news and used to
         * read identically. "Nothing coming up" over a portfolio with eleven
         * expiries in it, because a link arrived with ?overdue=1 on it, is the
         * one sentence this screen must never say wrongly.
         */
        <EmptyState title={isFiltered ? 'No matches' : 'Nothing coming up'}>
          {isFiltered
            ? 'Nothing in this window matches those filters. Clear them, or look further ahead.'
            : 'No agreements, notice periods, registrations or documents need attention in this window.'}
        </EmptyState>
      ) : (
        <>
          <ul className="space-y-3 lg:hidden">
            {filtered.map((row, i) => (
              <Card as="li" key={`${row.kind}-${row.entity_id}-${i}`} className="p-4">
                <div className="flex items-start justify-between gap-3">
                  <div className="min-w-0">
                    <p className="font-semibold text-ink">{row.title}</p>
                    <p className="mt-0.5 truncate text-sm text-ink-muted">{row.detail ?? '—'}</p>
                  </div>
                  <Countdown days={row.days_remaining} />
                </div>
                <p className="numeric mt-2 text-sm text-ink-subtle">
                  {row.due_on ? formatDate(row.due_on) : 'No date recorded'}
                  {row.property_name ? ` · ${row.property_name}` : ''}
                </p>
                {row.lease_id ? (
                  <ButtonLink
                    href={`/leases/${row.lease_id}`}
                    variant="secondary"
                    full
                    className="mt-3"
                  >
                    Open the lease
                  </ButtonLink>
                ) : null}
              </Card>
            ))}
          </ul>

          <Panel padded={false} className="hidden lg:block">
            <Table>
              <thead>
                <Tr>
                  <Th>What</Th>
                  <Th>Who and where</Th>
                  <Th>Date</Th>
                  <Th align="right">Time left</Th>
                  <Th align="right">
                    <span className="sr-only">Actions</span>
                  </Th>
                </Tr>
              </thead>
              <tbody>
                {filtered.map((row, i) => (
                  <Tr key={`${row.kind}-${row.entity_id}-${i}`} interactive>
                    <Td className="font-medium text-ink">{row.title}</Td>
                    <Td>
                      <span className="block text-ink">{row.detail ?? '—'}</span>
                      {row.property_name ? (
                        <Link
                          href={
                            row.property_id ? `/properties/${row.property_id}` : '/properties'
                          }
                          className="mt-0.5 block rounded-sm text-sm text-ink-muted hover:text-ink hover:underline"
                        >
                          {row.property_name}
                        </Link>
                      ) : null}
                    </Td>
                    <Td className="numeric whitespace-nowrap text-ink-muted">
                      {row.due_on ? formatDate(row.due_on) : '—'}
                    </Td>
                    <Td align="right">
                      <Countdown days={row.days_remaining} />
                    </Td>
                    <Td align="right">
                      {row.lease_id ? (
                        <ButtonLink href={`/leases/${row.lease_id}`} variant="secondary" size="sm">
                          Open lease
                        </ButtonLink>
                      ) : null}
                    </Td>
                  </Tr>
                ))}
              </tbody>
            </Table>
          </Panel>
        </>
      )}
    </>
  );
}

/** Negative means it has already lapsed, which reads as more urgent, not less. */
function Countdown({ days }: { days: number | null }) {
  if (days == null) return <Badge tone="neutral">No date</Badge>;
  if (days < 0) {
    return <Badge tone="overdue">{dayCount(Math.abs(days))} past</Badge>;
  }
  if (days === 0) return <Badge tone="overdue">Today</Badge>;
  // The day either side of today is the one somebody has to act on, and it was
  // the one this screen got wrong: "1 days" and "1 days past", on the most
  // urgent two badges it draws.
  if (days <= 14) return <Badge tone="partial">{dayCount(days)}</Badge>;
  return <Badge tone="neutral">{dayCount(days)}</Badge>;
}
