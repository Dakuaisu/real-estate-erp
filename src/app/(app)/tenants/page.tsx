'use client';

import Link from 'next/link';
import { usePathname, useRouter, useSearchParams } from 'next/navigation';
import { useQuery } from '@tanstack/react-query';
import { useCallback, useMemo, useState } from 'react';
import { useCanManagePortfolio } from '@/components/AppShell';
import { SkeletonCards } from '@/components/skeletons';
import {
Badge,
  ButtonLink,
  Card,
  EmptyState,
  ErrorState,
  FilterBar,
  FilterSelect,
  FilterSummary,
  PageHeader,
  SearchInput,
  ToggleChip,
  TruncationNote,
} from '@/components/ui';
import { formatMoney } from '@/lib/format';
import { formatIndianPhone } from '@/lib/phone';
import { LIST_LIMIT, isTruncated, keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import type { TenantDirectoryRow } from '@/lib/types';
import { rentDueLabel } from '@/lib/rent';

/**
 * Tenant list.
 *
 * A property manager sees only tenants they can reach — enforced by the
 * tenants_select policy, not by this page.
 *
 * Backed by get_tenant_directory() rather than a plain select, because two of
 * the three filters need information a tenant row does not carry: which
 * properties they occupy, and whether they currently owe anything. Doing that
 * per tenant in the browser would be one balance call per row; the RPC answers
 * it set-based in a single round trip, using the same dues-minus-payments
 * identity that FIFO allocation preserves.
 *
 * All filtering below is client-side over that one result. The list is a working
 * set for one team, not a public directory, so re-querying on every keystroke
 * would add latency without adding correctness.
 */
export default function TenantsPage() {
  const canManage = useCanManagePortfolio();
  const router = useRouter();
  const pathname = usePathname();
  const searchParams = useSearchParams();

  /*
   * The filters live in the URL, not in this component.
   *
   * A manager narrows the list to one building, opens a tenant, and presses
   * Back — and with the filter in useState, Back hands them the whole list
   * again. That is every drill-down, all day. It also means the list somebody is
   * looking at cannot be sent to anybody else, which is the other half of what a
   * URL is for.
   *
   * Two rules keep it worth having:
   *
   *   replace, never push. Six characters typed into the search box must not
   *   cost six presses of Back to get off this page.
   *
   *   a value at its default is deleted, not written. No filters means no query
   *   string at all, so plain /tenants stays plain and a link carries only what
   *   was actually chosen.
   */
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

  /*
   * The search box keeps its own copy and the URL is written FROM it, which is
   * the one place the rule above bends.
   *
   * router.replace() dispatches inside a React transition, and React does not
   * promise that a value updated in a transition reaches an input before the
   * next keystroke — the documented result is characters arriving late or out of
   * order, i.e. a search box that fights whoever is typing into it on exactly
   * the connection where this app is used. So the box is driven by state and the
   * URL is an output of it.
   *
   * Seeded once, on mount, which is the only moment that matters: nothing on
   * this page ever pushes, so arriving Back here is always a fresh mount reading
   * the URL the list was left with.
   */
  const [query, setQuery] = useState(() => searchParams.get('q') ?? '');

  function changeQuery(value: string) {
    setQuery(value);
    setFilters({ q: value === '' ? null : value });
  }

  const owingOnly = searchParams.get('owing') === '1';

  const { data, error, isPending } = useQuery({
    queryKey: keys.tenants,
    queryFn: () => rpc<TenantDirectoryRow[]>('get_tenant_directory', undefined, { limit: LIST_LIMIT }),
  });

  // Stabilised so the filter memos below do not re-run on every render:
  // `data ?? []` is a fresh array each time and would defeat them.
  const rows = useMemo(() => data ?? [], [data]);
  const partial = isTruncated(rows);

  // The property filter offers only properties that actually appear in the
  // list, so it can never present an option that returns nothing.
  const properties = useMemo(() => {
    const seen = new Map<string, string>();
    for (const row of rows) {
      row.property_ids.forEach((id, i) => {
        if (id && !seen.has(id)) seen.set(id, row.property_names[i] ?? 'Property');
      });
    }
    return [...seen.entries()]
      .map(([id, name]) => ({ id, name }))
      .sort((a, b) => a.name.localeCompare(b.name));
  }, [rows]);

  /*
   * A property the URL names but this list does not contain is ignored rather
   * than applied. The obvious way to get one is a colleague: two managers see
   * different properties (tenants_select decides which), so a filtered link
   * shared between them can easily name a property the reader cannot see. Left
   * alone, the dropdown would sit on a value it has no option for and the list
   * would be empty with nothing on screen explaining why.
   */
  const requestedProperty = searchParams.get('property') ?? 'all';
  const propertyId = properties.some((p) => p.id === requestedProperty)
    ? requestedProperty
    : 'all';

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    const digits = q.replace(/\D/g, '');

    return rows.filter((row) => {
      if (owingOnly && !(row.unpaid_rent_count > 0)) return false;
      if (propertyId !== 'all' && !row.property_ids.includes(propertyId)) return false;
      if (!q) return true;

      return (
        row.tenant_name.toLowerCase().includes(q) ||
        (digits.length > 0 && row.tenant_phone.includes(digits)) ||
        (row.tenant_email ?? '').toLowerCase().includes(q) ||
        row.property_names.some((n) => n.toLowerCase().includes(q)) ||
        row.unit_labels.some((l) => l.toLowerCase().includes(q))
      );
    });
  }, [rows, query, propertyId, owingOnly]);

  const owingCount = rows.filter((r) => r.unpaid_rent_count > 0).length;
  const isFiltered = query !== '' || propertyId !== 'all' || owingOnly;

  /*
   * Shown when there is something to filter OR something to clear. A filter
   * arriving from a link is live over an empty list too — /tenants?owing=1 for
   * somebody whose tenants have all paid — and gating the bar on rows alone took
   * the Clear away exactly where the empty state was telling them to clear it.
   * Not over an error, where the list is unknown rather than empty and the
   * filter is not what went wrong.
   */
  const showFilters = !isPending && !error && (rows.length > 0 || isFiltered);

  function resetFilters() {
    setQuery('');
    setFilters({ q: null, property: null, owing: null });
  }

  return (
    <>
      <PageHeader
        title="Tenants"
        subtitle={
          /*
           * The count is a claim about data we have, and a failed load has none.
           * isPending is false once the query settles either way, so an error
           * used to put "0 tenants you have access to." directly above "Could
           * not load tenants" — the header stating as fact the one thing the body
           * has just said it could not find out, and "you have no tenants" is
           * exactly the wrong thing to tell somebody whose list failed to load.
           */
          /*
            "you have access to" overstated it the moment tenants_select went
            portfolio-wide (20260810000100). Everyone sees every tenant now; what
            differs between staff is the agreements, balances and documents
            behind each one. On a screen that also shows money, the weaker claim
            is the honest one.
          */
          isPending || error
            ? 'Everyone in the portfolio.'
            : `${rows.length} ${rows.length === 1 ? 'tenant' : 'tenants'} in the portfolio.`
        }
        actions={canManage ? <ButtonLink href="/tenants/new">Add tenant</ButtonLink> : undefined}
      />

      {showFilters ? (
        <FilterBar>
          <SearchInput
            value={query}
            onChange={changeQuery}
            placeholder="Search name, number, property"
            label="Search tenants"
          />

          {properties.length > 1 ? (
            <FilterSelect
              label="Property"
              value={propertyId}
              onChange={(value) => setFilters({ property: value === 'all' ? null : value })}
            >
              <option value="all">All</option>
              {properties.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </FilterSelect>
          ) : null}

          {owingCount > 0 ? (
            <ToggleChip
              active={owingOnly}
              onClick={() => setFilters({ owing: owingOnly ? null : '1' })}
            >
              Rent due ({owingCount})
            </ToggleChip>
          ) : null}

          {/*
            Carries isFiltered because both controls above are conditional — one
            property, or nobody owing, and ?property= or ?owing=1 is a filter with
            no control of its own to switch back off.
          */}
          <FilterSummary
            active={isFiltered}
            shown={filtered.length}
            total={rows.length}
            noun="tenants"
            onReset={resetFilters}
          />
        </FilterBar>
      ) : null}

      {partial ? <TruncationNote noun="tenants" limit={LIST_LIMIT} /> : null}

      {error ? (
        <ErrorState title="Could not load tenants">{error.message}</ErrorState>
      ) : isPending ? (
        <SkeletonCards rows={4} label="Loading tenants" />
      ) : filtered.length === 0 ? (
        <EmptyState
          title={isFiltered ? 'No matches' : 'No tenants yet'}
          action={
            isFiltered ? undefined : canManage ? (
              <ButtonLink href="/tenants/new">Add your first tenant</ButtonLink>
            ) : undefined
          }
        >
          {isFiltered
            ? 'Nothing matches those filters. Try a different name, or clear them.'
            : /* Not "once they have been added and given a lease" — a tenant
                 appears the moment they are added, lease or not, and has done
                 since 20260810000100. */
              'Tenants appear here as soon as they are added.'}
        </EmptyState>
      ) : (
        <ul className="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-3">
          {filtered.map((tenant) => (
            <TenantCard key={tenant.tenant_id} tenant={tenant} />
          ))}
        </ul>
      )}
    </>
  );
}

function TenantCard({ tenant }: { tenant: TenantDirectoryRow }) {
  const outstanding = Number(tenant.total_outstanding);
  const rentDue = rentDueLabel(tenant.unpaid_rent_count);
  const hidden = tenant.hidden_lease_count;

  // One property reads as a place; several read as a count, because three
  // building names in a card this size is just noise.
  const visibleWhere =
    tenant.property_names.length === 0
      ? null
      : tenant.property_names.length === 1
        ? [tenant.unit_labels[0], tenant.property_names[0]].filter(Boolean).join(' · ')
        : `${tenant.property_names.length} properties`;

  /*
   * Everything on this row except the name and number is RLS-scoped, so a
   * tenant whose agreements are all on another manager's property arrives with
   * empty arrays and a zero balance — byte-identical to a tenant nobody has
   * placed yet. Drawing that as "No lease yet" with a Settled badge asserts two
   * things that are false, on the screen the office uses to decide who to chase.
   * hidden_lease_count is what tells the two apart (ASSUMPTIONS 6.11, 2.8).
   *
   * The mixed case is the one to keep in mind: a tenant with one agreement here
   * and one elsewhere has a real balance AND a short one. It gets the figure,
   * because a manager can act on their own arrears, plus a note that it is not
   * the whole story.
   */
  const elsewhere = hidden === 0 ? null : hidden === 1 ? '1 elsewhere' : `${hidden} elsewhere`;

  const where = visibleWhere
    ? elsewhere
      ? `${visibleWhere} · +${elsewhere}`
      : visibleWhere
    : elsewhere
      ? hidden === 1
        ? 'On a property you do not manage'
        : `On ${hidden} properties you do not manage`
      : 'No lease yet';

  const partialNote =
    hidden > 0 ? 'Only what they owe on your properties — they hold other agreements you cannot see.' : undefined;

  return (
    <Card as="li" className="transition-colors hover:border-line-strong">
      <Link href={`/tenants/${tenant.tenant_id}`} className="block px-4 py-3.5">
        <div className="flex items-start justify-between gap-3">
          <div className="min-w-0">
            <p className="truncate font-semibold text-ink">{tenant.tenant_name}</p>
            <p className="numeric mt-0.5 text-sm text-ink-muted">
              {formatIndianPhone(tenant.tenant_phone)}
            </p>
          </div>
          {outstanding > 0 ? (
            <span
              className="numeric shrink-0 text-sm font-semibold text-critical"
              title={partialNote ?? 'Electricity and charges'}
            >
              {formatMoney(outstanding)}
              {hidden > 0 ? '+' : ''}
            </span>
          ) : hidden > 0 && !rentDue ? (
            // Not "nothing to show" — an absent figure reads as settled, and
            // this tenant's balance is simply not ours to state.
            <span className="shrink-0 text-sm text-ink-subtle" title={partialNote}>
              Not shown
            </span>
          ) : null}
        </div>

        <div className="mt-2 flex items-center justify-between gap-3">
          <p className="min-w-0 truncate text-sm text-ink-subtle">{where}</p>
          {rentDue ? (
            <span title={partialNote}><Badge tone="overdue">{rentDue}</Badge></span>
          ) : outstanding > 0 ? (
            <Badge tone="overdue">Electricity or charges due</Badge>
          ) : hidden > 0 ? null : tenant.active_lease_count > 0 ? (
            <Badge tone="paid">Settled</Badge>
          ) : null}
        </div>
      </Link>
    </Card>
  );
}
