'use client';

import Link from 'next/link';
import { usePathname, useRouter, useSearchParams } from 'next/navigation';
import { useQuery } from '@tanstack/react-query';
import { useCallback, useMemo, useState } from 'react';
import { useIsOwnerAdmin } from '@/components/AppShell';
import { SkeletonList } from '@/components/skeletons';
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
  Panel,
  SearchInput,
  Table,
  Td,
  Th,
  Tr,
  TruncationNote,
} from '@/components/ui';
import { LIST_LIMIT, STALE, isTruncated, keys } from '@/lib/query';
import { rows as fetchRows } from '@/lib/rpc';
import { PROPERTY_TYPE_LABELS, type Property, type PropertyType } from '@/lib/types';

/*
 * Only the columns this screen renders. `select('*')` was shipping
 * type_specific_fields (jsonb) and drive_folder_id on every row of a 700-row
 * list, neither of which appears anywhere on this page — a payload a property
 * manager pays for on 4G before the list has drawn.
 */
type PropertyRow = Pick<Property, 'id' | 'name' | 'type' | 'address'> & {
  units: { count: number }[];
};

const LIST_COLUMNS = 'id, name, type, address, units(count)';

/**
 * Property list. A property manager sees only their assigned properties here —
 * not because this page filters anything, but because RLS does (Section 4).
 *
 * Four real columns (name, type, address, unit count) earn a table on desktop.
 */
export default function PropertiesPage() {
  const isOwnerAdmin = useIsOwnerAdmin();
  const router = useRouter();
  const pathname = usePathname();
  const searchParams = useSearchParams();

  // Filters in the URL, replace rather than push, defaults left out entirely.
  // The reasoning, and the reason the search box keeps a local copy, is written
  // out once on the tenant list — see src/app/(app)/tenants/page.tsx.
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

  const [query, setQuery] = useState(() => searchParams.get('q') ?? '');

  function changeQuery(value: string) {
    setQuery(value);
    setFilters({ q: value === '' ? null : value });
  }

  const { data, error, isPending } = useQuery({
    queryKey: keys.properties,
    staleTime: STALE.masterData,
    queryFn: () =>
      fetchRows<PropertyRow>((c) =>
        c.from('properties').select(LIST_COLUMNS).order('name').limit(LIST_LIMIT),
      ),
  });

  // Stabilised so the filter memos below do not re-run on every render:
  // `data ?? []` is a fresh array each time and would defeat them.
  const rows = useMemo(() => data ?? [], [data]);

  // Only the types actually present are offered, so the filter can never lead to
  // an empty list.
  const types = useMemo(() => {
    const present = new Set(rows.map((p) => p.type));
    return [...present].sort() as PropertyType[];
  }, [rows]);

  // A type the URL names but this list does not contain is ignored, for the same
  // reason as the property filter on the tenant list: two people see different
  // portfolios, so a link shared between them can name something the reader has
  // none of, and a dropdown sitting on a value it has no option for is worse
  // than no filter at all.
  const requestedType = searchParams.get('type') ?? 'all';
  const type = types.some((t) => t === requestedType) ? requestedType : 'all';

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    return rows.filter((p) => {
      if (type !== 'all' && p.type !== type) return false;
      if (!q) return true;
      return p.name.toLowerCase().includes(q) || (p.address ?? '').toLowerCase().includes(q);
    });
  }, [rows, query, type]);

  const isFiltered = query !== '' || type !== 'all';
  const partial = isTruncated(rows);

  /*
   * Shown when there is something to filter OR something to clear. A filter
   * arriving from a link is live over an empty list too — /properties?q=shop for
   * somebody who has none — and gating the bar on rows alone took the Clear away
   * exactly where the empty state was telling them to clear it. Not over an
   * error, where the list is unknown rather than empty and the filter is not
   * what went wrong.
   */
  const showFilters = !isPending && !error && (rows.length > 0 || isFiltered);

  function resetFilters() {
    setQuery('');
    setFilters({ q: null, type: null });
  }

  const unitCount = (property: PropertyRow) => property.units?.[0]?.count ?? 0;

  return (
    <>
      <PageHeader
        title="Properties"
        subtitle={
          /*
           * The count is a claim about data we have, and a failed load has none.
           * isPending is false once the query settles either way, so an error
           * used to put "0 properties you have access to." directly above "Could
           * not load properties" — the header stating as fact the one thing the
           * body has just said it could not find out, and the more alarming of
           * the two readings for a manager whose whole portfolio is in here.
           */
          isPending || error
            ? 'The properties you have access to.'
            : `${rows.length} ${rows.length === 1 ? 'property' : 'properties'} you have access to.`
        }
        actions={
          isOwnerAdmin ? <ButtonLink href="/properties/new">Add property</ButtonLink> : undefined
        }
      />

      {showFilters ? (
        <FilterBar>
          <SearchInput
            value={query}
            onChange={changeQuery}
            placeholder="Search by name or address"
            label="Search properties"
          />

          {types.length > 1 ? (
            <FilterSelect
              label="Type"
              value={type}
              onChange={(value) => setFilters({ type: value === 'all' ? null : value })}
            >
              <option value="all">All</option>
              {types.map((t) => (
                <option key={t} value={t}>
                  {PROPERTY_TYPE_LABELS[t]}
                </option>
              ))}
            </FilterSelect>
          ) : null}

          {/*
            Carries isFiltered because the Type dropdown above is conditional: on
            a single-type portfolio ?type=… is a filter with no control of its
            own, and this is then the only thing on screen that says so.
          */}
          <FilterSummary
            active={isFiltered}
            shown={filtered.length}
            total={rows.length}
            noun="properties"
            onReset={resetFilters}
          />
        </FilterBar>
      ) : null}

      {partial ? <TruncationNote noun="properties" limit={LIST_LIMIT} /> : null}

      {error ? (
        <ErrorState title="Could not load properties">{error.message}</ErrorState>
      ) : isPending ? (
        <SkeletonList rows={5} columns={4} label="Loading properties" />
      ) : filtered.length === 0 ? (
        <EmptyState
          title={isFiltered ? 'No matches' : 'No properties yet'}
          action={
            !isFiltered && isOwnerAdmin ? (
              <ButtonLink href="/properties/new">Add your first property</ButtonLink>
            ) : undefined
          }
        >
          {isFiltered
            ? 'Nothing matches those filters. Try a different name, or clear them.'
            : isOwnerAdmin
              ? 'Add a property, then add its units and leases.'
              : 'You have not been given any properties yet. Ask the office.'}
        </EmptyState>
      ) : (
        <>
          {/* Mobile and tablet: cards. */}
          <ul className="space-y-3 lg:hidden">
            {filtered.map((property) => (
              <Card as="li" key={property.id}>
                <Link href={`/properties/${property.id}`} className="block p-4">
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="truncate font-semibold text-ink">{property.name}</p>
                      {property.address ? (
                        <p className="mt-0.5 truncate text-sm text-ink-muted">{property.address}</p>
                      ) : null}
                    </div>
                    <Badge tone={property.type === 'residential' ? 'info' : 'neutral'}>
                      {PROPERTY_TYPE_LABELS[property.type]}
                    </Badge>
                  </div>
                  <p className="numeric mt-2 text-sm text-ink-subtle">
                    {unitCount(property)} {unitCount(property) === 1 ? 'unit' : 'units'}
                  </p>
                </Link>
              </Card>
            ))}
          </ul>

          {/* Desktop: records. */}
          <Panel padded={false} className="hidden lg:block">
            <Table>
              <thead>
                <Tr>
                  <Th>Property</Th>
                  <Th>Type</Th>
                  <Th>Address</Th>
                  <Th align="right">Units</Th>
                </Tr>
              </thead>
              <tbody>
                {filtered.map((property) => (
                  <Tr key={property.id} interactive>
                    <Td>
                      <Link
                        href={`/properties/${property.id}`}
                        className="rounded-sm font-medium text-ink hover:text-accent hover:underline"
                      >
                        {property.name}
                      </Link>
                    </Td>
                    <Td>
                      <Badge tone={property.type === 'residential' ? 'info' : 'neutral'}>
                        {PROPERTY_TYPE_LABELS[property.type]}
                      </Badge>
                    </Td>
                    <Td className="text-ink-muted">{property.address ?? '—'}</Td>
                    <Td align="right" className="numeric text-ink">
                      {unitCount(property)}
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
