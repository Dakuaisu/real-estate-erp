'use client';

import { useRouter, useSearchParams } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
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
  Textarea,
  TextInput,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { isUnreadableMoney, parseMoney, todayISO } from '@/lib/format';
import { LIST_LIMIT, STALE, isTruncated, keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import { PAID_BY_OPTIONS, REGISTRATION_STATUS_OPTIONS } from '@/lib/types';

/** Uncontrolled, so the whole form can stay a single FormData read on submit. */
function PaidBySelect({ name }: { name: string }) {
  return (
    <Select name={name} defaultValue="">
      <option value="">Not recorded</option>
      {PAID_BY_OPTIONS.map(([value, label]) => (
        <option key={value} value={value}>
          {label}
        </option>
      ))}
    </Select>
  );
}

type UnitOption = {
  id: string;
  label: string;
  // electricity_rate is the BUILDING's default price per unit
  // (20260816000100_property_electricity_rate.sql). It is fetched so picking a
  // unit can pre-fill the rate field below.
  properties: { name: string; electricity_rate: number | null } | null;
};
type TenantOption = { id: string; name: string };

/**
 * Create a lease: link a unit and a tenant, with rent amount, due day, deposit,
 * escalation terms and an optional electricity rate (Build Spec Section 7.1).
 *
 * Available to owner_admin, and to a property_manager for units in the
 * properties assigned to them — enforced by the leases_insert policy, not here.
 * The unit dropdown is already scoped by RLS, so a manager can only ever pick a
 * unit the policy would accept.
 */
export default function NewLeasePage() {
  const router = useRouter();
  const searchParams = useSearchParams();
  const queryClient = useQueryClient();
  const presetUnitId = searchParams.get('unitId') ?? '';
  /*
   * Same escape hatch as ?unitId, and it became necessary for the same reason on
   * the other axis. Until 20260810000100 a manager's tenant dropdown held only
   * their own tenants and could not realistically reach LIST_LIMIT; it now draws
   * the whole portfolio for everyone, so the tenant page links here with the
   * tenant already chosen rather than trusting them to be inside the cap.
   */
  const presetTenantId = searchParams.get('tenantId') ?? '';

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  /*
   * Which unit is picked, tracked only so the electricity rate can be pre-filled
   * from the building it belongs to.
   *
   * The rate is filled HERE rather than by a database trigger on purpose. The
   * submit below sends an explicit null when the box is blank, and null is a real
   * state — "this unit has no sub-meter". A trigger that filled it in would make
   * a non-metered lease impossible to create from this form: the operator clears
   * the box, the database puts the rate back, and nothing on screen says so.
   * Pre-filling a visible field keeps both behaviours — the common case is typed
   * for you, and deleting it still means what it has always meant.
   */
  const [selectedUnitId, setSelectedUnitId] = useState(presetUnitId);

  /*
   * The one field this form tracks, so "Ends on" can refuse a date before it.
   * The input keeps its defaultValue and stays uncontrolled like the rest — this
   * only mirrors what is in it, because a `min` has to be a value and there is
   * no other way to know one on a form that is read once on submit.
   *
   * leases/[id]/edit has had `min={form.startDate || undefined}` all along, so
   * an end date before the start was rejected on edit and accepted on create.
   * The database has leases_term_chk and would refuse it too — but only after
   * the whole form has been filled in and sent, which is the worst moment to
   * find out and the one the browser can prevent for free.
   */
  const [startDate, setStartDate] = useState(todayISO());

  /*
   * Both dropdowns, and both errors.
   *
   * A failed query used to become an empty array, and an empty array on this
   * screen does not read as a failure — it reads as "there are no tenants yet",
   * which the page then says in so many words. The likeliest ways to get here
   * are an expired session or a transient network blip, and the reasonable
   * response to being told there are no tenants is to go and create one. That is
   * how a duplicate contact gets made out of a two-second outage.
   */
  /*
   * Both dropdowns, and both errors.
   *
   * A failed query used to become an empty array, and an empty array on this
   * screen does not read as a failure — it reads as "there are no tenants yet",
   * which the page then says in so many words. The likeliest ways to get here
   * are an expired session or a transient network blip, and the reasonable
   * response to being told there are no tenants is to go and create one. That is
   * how a duplicate contact gets made out of a two-second outage.
   *
   * Cached now, rather than read fresh with a useEffect on every visit. This is
   * the heaviest read in the application — every unit and every tenant in the
   * portfolio, both of them — and starting a second agreement in a sitting used
   * to pay for all of it again.
   *
   * Bounded, too. There was no limit at all, which meant PostgREST's own cap
   * decided how many units you could pick from and said nothing about it. Now
   * the form asks for a number it knows and tells you when it has hit it, which
   * is the difference between a dropdown that is missing a unit and a dropdown
   * that is missing a unit AND looks complete.
   */
  const {
    data,
    error: loadError,
    isPending,
    refetch: reload,
  } = useQuery({
    queryKey: keys.leaseFormOptions,
    staleTime: STALE.masterData,
    queryFn: async () => {
      const supabase = createClient();
      const [unitResult, tenantResult] = await Promise.all([
        supabase
          .from('units')
          .select('id, label, properties(name, electricity_rate)')
          .order('label')
          .limit(LIST_LIMIT),
        supabase.from('tenants').select('id, name').order('name').limit(LIST_LIMIT),
      ]);

      const failed = unitResult.error ?? tenantResult.error;
      if (failed) throw new Error(friendlyDbError(failed.message));

      // Cast through unknown: without generated database types the client
      // cannot tell a many-to-one embed (an object) from a one-to-many one.
      const units = (unitResult.data ?? []) as unknown as UnitOption[];

      /*
       * Grouped by property, because the query orders by label alone.
       *
       * Across a portfolio that interleaves the "Flat 101" of every building
       * into a run of adjacent options separated only by what comes after the
       * dash — in a <select>, which cannot be searched, filtered or scanned two
       * columns at a time. Picking the right flat in the wrong building is a
       * lease against the wrong unit, and leases cannot be re-pointed once
       * created (see the re-identification trigger); it has to be ended and
       * entered again.
       *
       * Sorted here rather than in the .order() so that WHICH units come back
       * under LIST_LIMIT is unchanged — the truncation notice above the form is
       * about exactly that set. Sort is stable, so each property keeps the label
       * order the database returned.
       */
      units.sort((a, b) =>
        (a.properties?.name ?? '').localeCompare(b.properties?.name ?? '', 'en-IN'),
      );

      return {
        units,
        tenants: (tenantResult.data ?? []) as TenantOption[],
      };
    },
  });

  const units = data?.units ?? null;

  // The building behind the chosen unit, for the electricity default. A unit
  // that arrived by ?unitId= and fell outside the truncated list has no entry
  // here, so both come back undefined and the field stays blank rather than
  // guessing a price.
  const selectedUnit = units?.find((u) => u.id === selectedUnitId) ?? null;
  const buildingRate = selectedUnit?.properties?.electricity_rate ?? null;
  const buildingName = selectedUnit?.properties?.name ?? null;
  const tenants = data?.tenants ?? null;

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setBusy(true);

    const form = new FormData(event.currentTarget);
    const text = (key: string) => {
      const value = String(form.get(key) ?? '').trim();
      return value === '' ? null : value;
    };
    // parseMoney rather than Number, so "50,000" and "₹50000" survive. See the
    // note on that helper.
    const num = (key: string) => parseMoney(text(key));
    const escalation = text('escalation_terms');

    const unitId = String(form.get('unit_id'));
    const tenantId = String(form.get('tenant_id'));

    const dueDay = num('due_day');
    if (dueDay == null || dueDay < 1 || dueDay > 31) {
      setBusy(false);
      setError('The rent due day must be a number between 1 and 31.');
      return;
    }

    const unreadable = (
      [
        ['deposit', 'Agreed deposit'],
        ['electricity_rate', 'Price per electricity unit'],
        ['brokerage_amount', 'Brokerage'],
      ] as const
    ).find(([key]) => isUnreadableMoney(text(key) ?? ''));
    if (unreadable) {
      setBusy(false);
      setError(`${unreadable[1]} does not look like a number. Enter it like 50000 or 9.74.`);
      return;
    }

    const { data, error: insertError } = await createClient()
      .from('leases')
      .insert({
        unit_id: unitId,
        tenant_id: tenantId,
        due_day: dueDay,
        deposit: num('deposit'),
        electricity_rate: num('electricity_rate'),
        escalation_terms: escalation ? { notes: escalation } : null,
        start_date: text('start_date'),
        end_date: text('end_date'),
        possession_date: text('possession_date'),
        notice_period_days: num('notice_period_days'),
        lock_in_months: num('lock_in_months'),
        registration_status: text('registration_status') ?? 'not_required',
        stamp_duty_paid_by: text('stamp_duty_paid_by'),
        utilities_paid_by: text('utilities_paid_by'),
        brokerage_amount: num('brokerage_amount'),
        brokerage_paid_by: text('brokerage_paid_by'),
        parking_slots: num('parking_slots'),
      })
      .select('id')
      .single();

    if (insertError || !data) {
      setBusy(false);
      setError(friendlyDbError(insertError?.message));
      return;
    }
    /*
     * busy deliberately stays true from here to the end of the function.
     *
     * It used to be cleared before router.push(), which leaves "Save lease" live
     * for the whole of a client-side navigation — long enough on a phone for a
     * second tap. leases_one_active_per_unit stops the duplicate row, so nothing
     * is corrupted, but the second attempt comes back as "That unit already has
     * an active agreement. End the current one, or renew it, before starting
     * another." — blaming the user for picking an occupied unit when what
     * actually occupied it was their own save a second earlier.
     * properties/new documents this exact hazard and holds the flag; this screen
     * did not.
     */
    /*
     * The same set renew/page.tsx invalidates, and for the same reasons. Without
     * it the property still shows the unit as vacant with an "Add lease" button
     * for 30 seconds, the tenant directory still shows no agreement, and the new
     * term's expiry, lock-in and registration do not reach "Coming up" for up to
     * ten minutes.
     */
    void queryClient.invalidateQueries({ queryKey: keys.lease(data.id) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    void queryClient.invalidateQueries({ queryKey: keys.tenant(tenantId) });
    /*
     * Creating the lease is what earns document access to this tenant — it puts
     * them inside my_tenant_ids() via my_leased_tenant_ids(). The documents key
     * sits outside the keys.tenants prefix and nothing else invalidates it, and
     * its staleTime is STALE.masterData, so without this the manager who just
     * placed the tenant is told for five minutes that they have no documents.
     */
    void queryClient.invalidateQueries({ queryKey: keys.documents('tenant', tenantId) });
    // The unit's status is derived from its leases, so the property that owns it
    // changes with it. The unit list on this form carries the property name but
    // not its id, so the invalidation is by prefix.
    void queryClient.invalidateQueries({ queryKey: ['properties'] });
    void queryClient.invalidateQueries({ queryKey: ['upcoming'] });

    router.push(`/leases/${data.id}`);
  }

  const header = (
    <PageHeader
      title="Add a lease"
      subtitle="Links a tenant to a unit and sets the monthly rent reminder day."
      breadcrumbs={[{ label: 'Properties', href: '/properties' }, { label: 'Add a lease' }]}
      backHref="/properties"
    />
  );

  if (loadError && !data) {
    return (
      <div className="max-w-3xl">
        {header}
        <ErrorState title="Could not load the units and tenants">
          {loadError.message} Without them this form cannot offer you anything to choose from, so it is not
          showing you an empty one.
          <div className="mt-3">
            <Button variant="secondary" size="sm" onClick={() => void reload()}>
              Try again
            </Button>
          </div>
        </ErrorState>
      </div>
    );
  }

  if (isPending || units === null || tenants === null) {
    return (
      <div className="max-w-3xl">
        {header}
        <SkeletonForm fields={5} label="Loading units and tenants" />
      </div>
    );
  }

  return (
    <div className="max-w-3xl">
      {header}

      {tenants.length === 0 ? (
        <EmptyState title="Add a tenant first">
          A lease links a unit to a tenant, so the tenant needs to exist before you can create one.
        </EmptyState>
      ) : (
        <Panel>
          {/*
            * A dropdown cannot be windowed, searched or paged — it is a
            * <select>, and that is the whole of its interface. So when there are
            * more units or tenants than were asked for, the only honest thing
            * this form can do is say so and point at the route that does not go
            * through a picker at all.
            */}
          {isTruncated(units) || isTruncated(tenants) ? (
            <div className="mb-5">
              {/*
                The advice is split because the two halves have different
                answers, and the tenant half only started mattering when the
                tenant list went portfolio-wide (20260810000100). Telling
                somebody whose TENANT is missing to "start from its property
                page" sent them to a screen that presets the unit and leaves the
                same truncated tenant picker in front of them.
              */}
              <InfoNote>
                This portfolio has more than {LIST_LIMIT.toLocaleString('en-IN')} units or tenants,
                so the lists below are not complete. If the unit you want is missing, start from its
                property page — it is filled in for you from there. If the tenant is missing, open
                them from the Tenants list and use Add a lease.
              </InfoNote>
            </div>
          ) : null}
          <form onSubmit={submit} className="space-y-6">
            <Fieldset legend="Who and where" columns={2}>
              <Field label="Unit" required>
                {/*
                  A preset unit that is not in the list still gets an option.

                  Above 1000 units the picker is truncated, and the notice above
                  tells people to start from the property page instead — which
                  arrives here with ?unitId=. If that unit fell outside the
                  truncated list, the <select> had no matching option, silently
                  fell back to "Choose a unit…", and the form's own advice led
                  to a dead end. The label is unknown here (it was not in the
                  fetched page), so it says what it honestly can.
                */}
                <Select
                  name="unit_id"
                  defaultValue={presetUnitId}
                  required
                  onChange={(e) => setSelectedUnitId(e.target.value)}
                >
                  <option value="">Choose a unit…</option>
                  {presetUnitId && !units.some((u) => u.id === presetUnitId) ? (
                    <option value={presetUnitId}>The unit you came from</option>
                  ) : null}
                  {units.map((unit) => (
                    <option key={unit.id} value={unit.id}>
                      {unit.label}
                      {unit.properties?.name ? ` — ${unit.properties.name}` : ''}
                    </option>
                  ))}
                </Select>
              </Field>

              <Field label="Tenant" required>
                {/* A preset tenant outside the truncated list gets an option too
                    — see the note on the unit picker above. */}
                <Select name="tenant_id" required defaultValue={presetTenantId}>
                  <option value="">Choose a tenant…</option>
                  {presetTenantId && !tenants.some((t) => t.id === presetTenantId) ? (
                    <option value={presetTenantId}>The tenant you came from</option>
                  ) : null}
                  {tenants.map((tenant) => (
                    <option key={tenant.id} value={tenant.id}>
                      {tenant.name}
                    </option>
                  ))}
                </Select>
              </Field>
            </Fieldset>

            {/*
              No rent amount. This system records WHEN rent is due and whether it
              has been received, not what it is worth — that left on 22 August
              (20260822000800). The due day stays: it decides when the reminder is
              raised and when the tenant lands on the chase list.
            */}
            <Fieldset legend="Rent" columns={2}>
              <Field label="Rent due on day" hint="Day of the month, 1 to 31." required>
                <TextInput
                  name="due_day"
                  inputMode="numeric"
                  type="number"
                  min={1}
                  max={31}
                  defaultValue={5}
                  required
                />
              </Field>

              <Field label="Agreed deposit" hint="Optional.">
                <TextInput name="deposit" inputMode="decimal" />
              </Field>

              <Field label="Escalation terms" hint="Optional." className="md:col-span-2">
                <Textarea
                  name="escalation_terms"
                  rows={2}
                  placeholder="e.g. 5% every year from April"
                />
              </Field>
            </Fieldset>

            <Fieldset legend="Term" columns={2}>
              <Field
                label="Starts on"
                hint="Rent is not raised for months before this date."
              >
                {/*
                  Defaulted to today. Left blank, start_date is NULL and the
                  generator's anchor falls back to the current month, so months
                  the agreement was already live for are never raised — and its
                  "was this lease live during this month?" test is skipped
                  altogether, which bills a lease starting next month for this
                  one. Today is the common case and is visibly wrong when it is
                  not; a blank field is neither. It also gives "Ends on" below
                  something to bound against.
                */}
                <TextInput
                  name="start_date"
                  type="date"
                  defaultValue={todayISO()}
                  onChange={(e) => setStartDate(e.target.value)}
                />
              </Field>

              <Field label="Ends on" hint="Leave blank for an open-ended agreement.">
                <TextInput name="end_date" type="date" min={startDate || undefined} />
              </Field>

              <Field label="Possession given on" hint="Optional.">
                <TextInput name="possession_date" type="date" />
              </Field>

              <Field label="Notice required" hint="In days. Optional.">
                <TextInput name="notice_period_days" type="number" min={0} max={365} />
              </Field>

              <Field label="Lock-in" hint="In months. Optional.">
                <TextInput name="lock_in_months" type="number" min={0} max={240} />
              </Field>

              <Field label="Parking slots" hint="Optional.">
                <TextInput name="parking_slots" type="number" min={0} />
              </Field>
            </Fieldset>

            <Fieldset legend="Agreement and costs" columns={2}>
              <Field label="Registration">
                <Select name="registration_status" defaultValue="not_required">
                  {REGISTRATION_STATUS_OPTIONS.map(([value, label]) => (
                    <option key={value} value={value}>
                      {label}
                    </option>
                  ))}
                </Select>
              </Field>

              <Field label="Stamp duty paid by">
                <PaidBySelect name="stamp_duty_paid_by" />
              </Field>

              <Field label="Utilities paid by">
                <PaidBySelect name="utilities_paid_by" />
              </Field>

              <Field label="Brokerage" hint="Optional.">
                <TextInput name="brokerage_amount" inputMode="decimal" />
              </Field>

              <Field label="Brokerage paid by">
                <PaidBySelect name="brokerage_paid_by" />
              </Field>
            </Fieldset>

            <Fieldset legend="Electricity" columns={1}>
              <Field
                label="Price per electricity unit"
                hint={
                  buildingRate != null
                    ? `Filled in from ${buildingName ?? 'the property'}, which bills at ${buildingRate} a unit. Change it for a shop on its own price, or clear it if this unit has no meter.`
                    : 'Optional. Set this if the unit has its own meter and electricity is charged on top of rent. You can change it later.'
                }
              >
                {/*
                  key on the unit: switching to a unit in another building has to
                  re-seed the field, and an uncontrolled input keeps its first
                  defaultValue for ever without a remount.
                */}
                <TextInput
                  key={selectedUnitId}
                  name="electricity_rate"
                  inputMode="decimal"
                  placeholder="e.g. 13"
                  defaultValue={buildingRate != null ? String(buildingRate) : ''}
                />
              </Field>
            </Fieldset>

            <InfoNote>
              Recurring charges like CAM and parking are added on the lease once it exists, so you
              can set each one&apos;s amount and start month.
            </InfoNote>

            {error ? <ErrorNote>{error}</ErrorNote> : null}

            <FormActions>
              <Button type="button" variant="ghost" onClick={() => router.back()}>
                Cancel
              </Button>
              <Button type="submit" disabled={busy}>
                {busy ? 'Saving…' : 'Save lease'}
              </Button>
            </FormActions>
          </form>
        </Panel>
      )}
    </div>
  );
}
