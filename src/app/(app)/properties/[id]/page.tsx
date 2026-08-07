'use client';

import Link from 'next/link';
import { useParams, useSearchParams } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useCallback, useState } from 'react';
import {
  useCanLogPayments,
  useCanManagePortfolio,
  useCanUploadDocuments,
  useIsOwnerAdmin,
} from '@/components/AppShell';
import { DocumentPanel } from '@/components/DocumentPanel';
import { MonthSheetExport } from '@/components/MonthSheetExport';
import { SkeletonDetail, SkeletonList } from '@/components/skeletons';
import {
  Badge,
  Button,
  ButtonLink,
  DetailList,
  EmptyState,
  ErrorNote,
  ErrorState,
  Field,
  InfoNote,
  PageHeader,
  Panel,
  Table,
  Td,
  TextInput,
  Th,
  Tr,
} from '@/components/ui';
import { formatMoney } from '@/lib/format';
import { friendlyDbError } from '@/lib/errors';
import { driveWarningMessage } from '@/lib/drive-warning';
import { LIST_LIMIT, STALE, keys } from '@/lib/query';
import { maybeOne, rpc } from '@/lib/rpc';
import { createClient } from '@/lib/supabase/client';
import {
  PROPERTY_TYPE_LABELS,
  UNIT_AVAILABILITY_OPTIONS,
  UNIT_STATUS_LABELS,
  type Property,
  type UnitAvailability,
  type UnitDirectoryRow,
  type UnitStatus,
} from '@/lib/types';

/**
 * Occupied is the normal state and should not shout; a unit somebody has taken
 * out of circulation should. Vacant sits in between — worth noticing, not a
 * problem.
 */
const STATUS_TONE: Record<UnitStatus, 'paid' | 'overdue' | 'partial' | 'neutral' | 'info'> = {
  occupied: 'paid',
  vacant: 'info',
  notice_period: 'partial',
  under_maintenance: 'overdue',
  blocked: 'overdue',
  reserved: 'partial',
  unavailable: 'overdue',
  available: 'info',
};



/**
 * Property record. Units are the substance of this page, so they get the main
 * column and a real table on desktop; type-specific terms and documents move to a
 * side column.
 */
export default function PropertyDetailPage() {
  const params = useParams<{ id: string }>();
  const searchParams = useSearchParams();
  const isOwnerAdmin = useIsOwnerAdmin();
  // Editing the property record itself stays with the owner; adding units and
  // leases inside it does not (units_insert / leases_insert).
  const canManage = useCanManagePortfolio();
  // Matches payments_insert. The accountant can see every rupee owed on this
  // page and may not record a receipt, so offering them the button would only
  // ever produce a permission error.
  const canLogPayments = useCanLogPayments();
  const canUploadDocuments = useCanUploadDocuments();

  const propertyId = params.id;
  const queryClient = useQueryClient();

  const propertyQuery = useQuery({
    queryKey: keys.property(propertyId),
    // The property record itself: a name and an address. The unit list below
    // carries the money and keeps the default freshness.
    staleTime: STALE.masterData,
    queryFn: () =>
      maybeOne<Property>((c) => c
          .from('properties')
          .select('id, name, type, address, type_specific_fields, drive_folder_id, created_at')
          .eq('id', propertyId)
          .maybeSingle()),
  });

  // Units come from the directory RPC rather than a plain select, because the
  // status a user needs is half stored and half derived from the leases on the
  // unit — see get_unit_directory(). Deriving it here would put a second copy
  // of that rule in the browser.
  const unitsQuery = useQuery({
    queryKey: keys.propertyUnits(propertyId),
    queryFn: () =>
      rpc<UnitDirectoryRow[]>('get_unit_directory', { p_property_id: propertyId }, { limit: LIST_LIMIT }),
  });

  const property = propertyQuery.data ?? null;
  const units = unitsQuery.data ?? null;

  // Adding a unit or changing its availability moves the derived status, so the
  // unit list is what has to be refetched — the property record itself has not
  // changed.
  const load = useCallback(() => {
    void queryClient.invalidateQueries({ queryKey: keys.propertyUnits(propertyId) });

    /*
     * The property LIST too, which is the one direction the prefix convention
     * does not cover.
     *
     * keys.propertyUnits(id) is ['properties', id, 'units'] and keys.properties
     * is ['properties']. TanStack matches a filter key as a PREFIX of a query
     * key, so invalidating the child cannot touch the parent — and the list
     * selects units(count) at STALE.masterData, five minutes. Add a unit and the
     * list kept showing the old count for the rest of that window. The keys were
     * shaped as a hierarchy precisely so invalidation would be easy to reason
     * about; this is the case where reasoning about it downwards is wrong.
     */
    void queryClient.invalidateQueries({ queryKey: keys.properties });

    /*
     * And the "Start an agreement" pickers, which are their own cached list.
     *
     * keys.leaseFormOptions holds every unit and every tenant for the two
     * dropdowns on the new-lease form, at STALE.masterData — five minutes. It was
     * invalidated by nothing at all, so the workflow the app itself steers people
     * through (open Start an agreement, find the unit or tenant missing, add it,
     * come back) returned to a cached dropdown that still omitted it. That is the
     * duplicate-tenant trap 20260803000500 widened RLS to prevent, reintroduced
     * on the client.
     */
    void queryClient.invalidateQueries({ queryKey: keys.leaseFormOptions });
  }, [queryClient, propertyId]);

  if (propertyQuery.isPending) {
    return (
      <>
        <PageHeader title="Property" backHref="/properties" />
        <SkeletonDetail label="Loading property" />
      </>
    );
  }

  // A failed read is not a missing property. See the note on the same branch in
  // leases/[id]/page.tsx — this is the shape that produced "not one of yours"
  // whenever the network dropped.
  if (propertyQuery.error) {
    return (
      <>
        <PageHeader
          title="Property"
          breadcrumbs={[{ label: 'Properties', href: '/properties' }, { label: 'Property' }]}
          backHref="/properties"
        />
        {/*
          The message as thrown, not mapped a second time. lib/rpc raises through
          friendlyDbError already, so running it again feeds a sentence it has
          never seen back into itself — and almost every readable message it had
          just produced came back out as "Something went wrong (ref …)".

          The setError(friendlyDbError(...)) calls further down are a different
          case and correct: those read a raw createClient() result, which nothing
          has mapped yet.
        */}
        <ErrorState
          title="Could not load this property"
          action={<Button onClick={() => void propertyQuery.refetch()}>Try again</Button>}
        >
          {propertyQuery.error.message}
        </ErrorState>
      </>
    );
  }

  if (!property) {
    return (
      <>
        <PageHeader
          title="Property not found"
          breadcrumbs={[{ label: 'Properties', href: '/properties' }, { label: 'Not found' }]}
          backHref="/properties"
        />
        <EmptyState title="Not available">
          This property either does not exist or is not one of yours.
        </EmptyState>
      </>
    );
  }

  const extras = property.type_specific_fields ?? {};
  const commercialTerms = [
    extras.cam_charges != null
      ? { label: 'CAM charges', value: formatMoney(Number(extras.cam_charges)) }
      : null,
    extras.cam_terms ? { label: 'CAM terms', value: String(extras.cam_terms) } : null,
    extras.escalation_clause
      ? { label: 'Escalation clause', value: String(extras.escalation_clause) }
      : null,
  ].filter(Boolean) as Array<{ label: string; value: string }>;

  return (
    <>
      <PageHeader
        title={property.name}
        subtitle={property.address ?? undefined}
        breadcrumbs={[{ label: 'Properties', href: '/properties' }, { label: property.name }]}
        backHref="/properties"
        actions={
          isOwnerAdmin ? (
            <ButtonLink href={`/properties/${property.id}/edit`} variant="secondary" size="sm">
              Edit property
            </ButtonLink>
          ) : undefined
        }
        meta={
          <div className="flex flex-wrap items-center gap-2">
            <Badge tone={property.type === 'residential' ? 'info' : 'neutral'}>
              {PROPERTY_TYPE_LABELS[property.type]}
            </Badge>
            {units ? (
              <span className="numeric text-sm text-ink-muted">
                {units.length} {units.length === 1 ? 'unit' : 'units'}
              </span>
            ) : null}
          </div>
        }
      />

      <div className="space-y-4">
        {/*
          Looked up from a code, never taken from the URL as text. An
          unrecognised code renders nothing at all, which is the right answer to
          a hand-written link.
        */}
        {driveWarningMessage(searchParams.get('drive_warning'), 'property') ? (
          <InfoNote>{driveWarningMessage(searchParams.get('drive_warning'), 'property')}</InfoNote>
        ) : null}
        {/*
          There used to be a loose ErrorNote here rendering
          `propertyQuery.error ?? unitsQuery.error`. The property half of that was
          already unreachable — line 160 returns on it — so in practice this was
          the ONLY place a units failure was reported: a sentence floating above a
          panel that still looked like an empty property, with nothing to retry.
          The panel now reports its own failure, next to the thing that failed and
          with a button that fixes it, so this is gone rather than duplicated.
        */}
      </div>

      <div className="mt-4 grid gap-5 lg:grid-cols-[minmax(0,1fr)_22.5rem] lg:items-start">
        <div className="space-y-5">
          <Panel
            title="Units"
            description="Each unit and the lease currently on it."
            padded={false}
            footer={
              canManage ? <AddUnitForm propertyId={property.id} onAdded={load} /> : undefined
            }
          >
            {/*
              In flight, failed, and genuinely empty are three different things.
              This rendered all three as an empty panel: `units` is null while
              loading AND null on failure, so a property whose unit list could not
              be read looked exactly like a property with no units — on the panel
              that carries the "Owed" figures and the Log payment links. The
              property record beside it has had a skeleton and a Try again since
              the beginning; the list that holds the money had neither.
            */}
            {unitsQuery.isPending ? (
              <div className="p-4">
                <SkeletonList rows={4} columns={4} label="Loading the units" />
              </div>
            ) : unitsQuery.isError ? (
              <div className="p-4">
                <ErrorState
                  title="Could not load the units"
                  action={
                    <Button
                      variant="secondary"
                      size="sm"
                      onClick={() => void unitsQuery.refetch()}
                    >
                      Try again
                    </Button>
                  }
                >
                  {unitsQuery.error?.message ?? 'Please try again.'}
                </ErrorState>
              </div>
            ) : units === null ? null : units.length === 0 ? (
              <div className="p-4">
                <EmptyState title="No units yet">
                  Add the flats, offices or sheds in this property, then create a lease on each.
                </EmptyState>
              </div>
            ) : (
              <>
                {/* Mobile and tablet. */}
                <ul className="divide-y divide-line lg:hidden">
                  {units.map((unit) => (
                    <li key={unit.unit_id} className="px-4 py-3">
                      <div className="flex items-start justify-between gap-3">
                        <div className="min-w-0">
                          <p className="font-semibold text-ink">{unit.unit_label}</p>
                          {unit.tenant_name ? (
                            <p className="truncate text-sm text-ink-muted">
                              {unit.tenant_name} ·{' '}
                              <span className="numeric">
                                {formatMoney(unit.rent_amount ?? 0)}
                              </span>
                            </p>
                          ) : (
                            <p className="text-sm text-ink-subtle">No lease on this unit</p>
                          )}
                        </div>
                        <div className="shrink-0 text-right">
                          <Badge tone={STATUS_TONE[unit.status]}>
                            {UNIT_STATUS_LABELS[unit.status]}
                          </Badge>

                          {/*
                            What is owed used to be a desktop-only column, which
                            is the wrong way round: the phone is where somebody
                            standing outside the shop needs the number.
                          */}
                          {Number(unit.total_outstanding) > 0 ? (
                            <p className="numeric mt-1 text-sm font-semibold text-critical">
                              {formatMoney(unit.total_outstanding)} owed
                            </p>
                          ) : null}

                          {unit.lease_id ? (
                            <Link
                              href={`/leases/${unit.lease_id}`}
                              className="mt-1 block rounded-sm text-sm font-medium text-accent"
                            >
                              Open lease
                            </Link>
                          ) : canManage ? (
                            <Link
                              href={`/leases/new?unitId=${unit.unit_id}`}
                              className="mt-1 block rounded-sm text-sm font-medium text-accent"
                            >
                              Add lease
                            </Link>
                          ) : null}
                        </div>
                      </div>

                      {/*
                        Cash in hand, in the building.

                        The row already knows what this unit owes and which lease
                        it is owed on; without this the only way to record the
                        note being handed over is the lease page and then the
                        payment form — two loads on 4G, standing in a stairwell,
                        while somebody waits. It appears only where there is
                        something to pay against.
                      */}
                      {unit.lease_id && canLogPayments && Number(unit.total_outstanding) > 0 ? (
                        <ButtonLink
                          href={`/leases/${unit.lease_id}/log-payment`}
                          variant="secondary"
                          size="sm"
                          className="mt-2"
                        >
                          Log payment
                        </ButtonLink>
                      ) : null}

                      {/*
                        On its own line, with room to read.

                        This control used to render ONLY inside the desktop
                        table, so below 1024px — the width this app's own notes
                        call field work — a property manager standing in the
                        building could not mark a unit under maintenance, even
                        though units_update permits it and the control exists
                        three hundred pixels wider. It does not go in the narrow
                        right-hand column beside the badge, because it is a
                        sentence ("Under maintenance", "From the lease") and that
                        column truncates it to three words and an ellipsis.
                      */}
                      {canManage ? (
                        <div className="mt-2">
                          <UnitStatusControl
                            unit={unit}
                            canManage={canManage}
                            onChanged={load}
                            hideBadge
                          />
                        </div>
                      ) : unit.availability_note ? (
                        <p className="mt-1 text-xs text-ink-subtle">{unit.availability_note}</p>
                      ) : null}
                    </li>
                  ))}
                </ul>

                {/* Desktop. */}
                {/*
                  Four columns, not six. This panel sits beside a 22.5rem side
                  column, so the table has about 680px to work in — rent and the
                  amount owed as separate columns pushed the action button off
                  the edge. Rent sits under the tenant instead, which is also
                  where the mobile card puts it.
                */}
                <Table className="hidden lg:table">
                  <thead>
                    <Tr>
                      <Th>Unit</Th>
                      <Th>Status</Th>
                      <Th>Tenant</Th>
                      <Th align="right">Owed</Th>
                      <Th align="right">
                        <span className="sr-only">Actions</span>
                      </Th>
                    </Tr>
                  </thead>
                  <tbody>
                    {units.map((unit) => (
                      <Tr key={unit.unit_id} interactive>
                        <Td className="whitespace-nowrap font-medium text-ink">
                          {unit.unit_label}
                        </Td>
                        <Td>
                          <UnitStatusControl
                            unit={unit}
                            canManage={canManage}
                            onChanged={load}
                          />
                        </Td>
                        <Td>
                          {unit.tenant_id ? (
                            <>
                              <Link
                                href={`/tenants/${unit.tenant_id}`}
                                className="block rounded-sm text-ink hover:text-accent hover:underline"
                              >
                                {unit.tenant_name}
                              </Link>
                              <span className="numeric mt-0.5 block text-sm text-ink-muted">
                                {formatMoney(unit.rent_amount ?? 0)}
                              </span>
                            </>
                          ) : (
                            <span className="text-ink-subtle">—</span>
                          )}
                        </Td>
                        <Td
                          align="right"
                          className={`numeric ${
                            Number(unit.total_outstanding) > 0
                              ? 'font-semibold text-critical'
                              : 'text-ink-subtle'
                          }`}
                        >
                          {Number(unit.total_outstanding) > 0
                            ? formatMoney(unit.total_outstanding)
                            : '—'}
                        </Td>
                        <Td align="right">
                          {/*
                            Wraps rather than overflows. This column shares about
                            680px with four others — see the note on the table
                            above, which is there because an earlier layout
                            pushed the single action button off the edge — so a
                            second one drops to its own line instead of widening
                            the column.
                          */}
                          <div className="flex flex-wrap items-center justify-end gap-2">
                            {/* Same reason as the card list: the amount owed and
                                the lease are both already in this row. */}
                            {unit.lease_id &&
                            canLogPayments &&
                            Number(unit.total_outstanding) > 0 ? (
                              <ButtonLink
                                href={`/leases/${unit.lease_id}/log-payment`}
                                variant="secondary"
                                size="sm"
                                className="whitespace-nowrap"
                              >
                                Log payment
                              </ButtonLink>
                            ) : null}
                            {unit.lease_id ? (
                              <ButtonLink
                                href={`/leases/${unit.lease_id}`}
                                variant="secondary"
                                size="sm"
                                className="whitespace-nowrap"
                              >
                                Open lease
                              </ButtonLink>
                            ) : canManage ? (
                              <ButtonLink
                                href={`/leases/new?unitId=${unit.unit_id}`}
                                variant="secondary"
                                size="sm"
                                className="whitespace-nowrap"
                              >
                                Add lease
                              </ButtonLink>
                            ) : null}
                          </div>
                        </Td>
                      </Tr>
                    ))}
                  </tbody>
                </Table>
              </>
            )}
          </Panel>
        </div>

        <aside className="space-y-5">
          <Panel title="Property details">
            <DetailList
              items={[
                { label: 'Type', value: PROPERTY_TYPE_LABELS[property.type] },
                { label: 'Address', value: property.address ?? '—' },
                ...commercialTerms,
              ]}
            />
          </Panel>

          <MonthSheetExport propertyId={property.id} />

          <DocumentPanel
            entityType="property"
            entityId={property.id}
            driveFolderId={property.drive_folder_id}
            canUpload={canUploadDocuments}
          />
        </aside>
      </div>
    </>
  );
}

/**
 * The unit's status, and — for whoever can change it — the half of it that is a
 * decision rather than a consequence.
 *
 * Only the deliberate states are editable. Occupied, vacant and on notice come
 * from the leases on the unit and are not offered as choices, because setting
 * "vacant" on a unit that has a tenant in it would create a second, wrong answer
 * to a question the leases already answer.
 */
function UnitStatusControl({
  unit,
  canManage,
  onChanged,
  hideBadge = false,
}: {
  unit: UnitDirectoryRow;
  canManage: boolean;
  onChanged: () => void;
  /** The mobile card already shows the status badge in its own column. */
  hideBadge?: boolean;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!canManage) {
    return (
      <div className="flex flex-col items-start gap-1">
        {hideBadge ? null : (
          <Badge tone={STATUS_TONE[unit.status]}>{UNIT_STATUS_LABELS[unit.status]}</Badge>
        )}
        {unit.availability_note ? (
          <span className="text-xs text-ink-subtle">{unit.availability_note}</span>
        ) : null}
      </div>
    );
  }

  async function change(availability: UnitAvailability) {
    setError(null);
    setBusy(true);
    const { error: updateError } = await createClient()
      .from('units')
      .update({ availability })
      .eq('id', unit.unit_id);

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    onChanged();
  }

  return (
    <div className="flex flex-col items-start gap-1">
      {hideBadge ? null : (
        <Badge tone={STATUS_TONE[unit.status]}>{UNIT_STATUS_LABELS[unit.status]}</Badge>
      )}
      <select
        value={unit.availability}
        disabled={busy}
        onChange={(e) => void change(e.target.value as UnitAvailability)}
        aria-label={`Availability of ${unit.unit_label}`}
        /* The narrow cap is for the desktop table, which shares its row with
           four other columns. On a phone the control has the width of the card
           and truncating it to "Under maint…" helps nobody. */
        className="max-w-full truncate rounded-control border border-line bg-surface px-2 py-1 text-xs text-ink-muted hover:text-ink focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent lg:max-w-[8.5rem] lg:border-0 lg:bg-transparent lg:px-0 lg:py-0 lg:text-ink-subtle"
      >
        {UNIT_AVAILABILITY_OPTIONS.map(([value, label]) => (
          <option key={value} value={value}>
            {/* "Available" would contradict the badge above it on an occupied
                unit. What this option really means is "do not override". */}
            {value === 'available' ? 'From the lease' : label}
          </option>
        ))}
      </select>
      {unit.availability_note ? (
        <span className="text-xs text-ink-subtle lg:max-w-[10rem]">{unit.availability_note}</span>
      ) : null}
      {error ? <span className="text-xs text-critical">{error}</span> : null}
    </div>
  );
}

function AddUnitForm({ propertyId, onAdded }: { propertyId: string; onAdded: () => void }) {
  const [open, setOpen] = useState(false);
  const [label, setLabel] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!open) {
    return (
      <Button variant="secondary" size="sm" onClick={() => setOpen(true)}>
        Add a unit
      </Button>
    );
  }

  return (
    <form
      className="space-y-3"
      onSubmit={async (event) => {
        event.preventDefault();
        // The other half of the pair that had neither a client guard nor a
        // database constraint behind it. units_property_label_uk does exist, so
        // a true double tap is refused — but it is refused with a message about
        // a duplicate name, blaming the user for their own first tap.
        if (busy) return;
        setError(null);
        setBusy(true);

        const { error: insertError } = await createClient()
          .from('units')
          .insert({ property_id: propertyId, label: label.trim() });

        setBusy(false);
        if (insertError) {
          setError(friendlyDbError(insertError.message));
          return;
        }
        setLabel('');
        setOpen(false);
        onAdded();
      }}
    >
      <div className="sm:max-w-sm">
        <Field label="Unit name or number" required>
          <TextInput
            value={label}
            onChange={(e) => setLabel(e.target.value)}
            placeholder="e.g. Flat 101"
            required
            autoFocus
          />
        </Field>
      </div>
      {error ? <ErrorNote>{error}</ErrorNote> : null}
      <div className="flex gap-2">
        <Button type="submit" size="sm" disabled={busy}>
          {busy ? 'Saving…' : 'Save unit'}
        </Button>
        <Button type="button" variant="ghost" size="sm" onClick={() => setOpen(false)}>
          Cancel
        </Button>
      </div>
    </form>
  );
}
