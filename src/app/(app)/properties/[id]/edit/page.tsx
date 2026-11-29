'use client';

import { useParams, useRouter } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { SkeletonForm } from '@/components/skeletons';
import {
  Button,
  ErrorNote,
  ErrorState,
  Field,
  Fieldset,
  FormActions,
  PageHeader,
  Panel,
  Select,
  Textarea,
  TextInput,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatMoney, parseMoney } from '@/lib/format';
import { STALE, keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import { PROPERTY_TYPE_LABELS, type Property, type PropertyType } from '@/lib/types';

/** "a, b and c" — for naming a list of things inside a sentence. */
function listSentence(items: string[]): string {
  if (items.length <= 1) return items[0] ?? '';
  return `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`;
}

/**
 * Edit a property. Owner/Admin only — a property manager attempting this is
 * rejected by the properties_update policy, not by this page.
 *
 * The Drive folder is intentionally not renamed when the property name changes:
 * the folder name carries the record id, so it stays findable and no Drive write
 * is needed here.
 */
export default function EditPropertyPage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const propertyId = params.id;
  const queryClient = useQueryClient();

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * The same key and the same seven columns the detail page reads, so arriving
   * here from the property page finds the record already in the cache and the
   * form draws immediately. It used to be a useEffect + useState pair, which
   * meant the cache could not see it: every visit was a cold read of data that
   * had been in memory the whole time, and no write anywhere could invalidate
   * it.
   */
  const {
    data: property,
    error: loadError,
    isPending,
    refetch,
  } = useQuery({
    queryKey: keys.property(propertyId),
    staleTime: STALE.masterData,
    queryFn: async (): Promise<Property> => {
      const { data, error: readError } = await createClient()
        .from('properties')
        .select('id, name, type, address, type_specific_fields, electricity_rate, drive_folder_id, created_at')
        .eq('id', propertyId)
        .maybeSingle();

      /*
       * Thrown rather than swallowed. The first version of this discarded the
       * error entirely, so a failed read left the skeleton spinning until the
       * tab was closed — no message, no retry, nothing to say it was not just
       * slow.
       */
      if (readError) throw new Error(friendlyDbError(readError.message));
      if (!data) throw new Error('This property either does not exist or is not one of yours.');
      return data as Property;
    },
  });

  /*
   * Null until somebody picks something, then their choice. Seeding a useState
   * from the query in an effect would be a second source of truth for the same
   * fact and would go stale the moment the query refetched.
   */
  const [pickedType, setPickedType] = useState<PropertyType | null>(null);
  const type: PropertyType = pickedType ?? property?.type ?? 'residential';


  /*
   * Only when there is nothing to show. This screen refetches on window focus,
   * and a field worker who tabs away on a bad connection and comes back must not
   * find the form they were filling in replaced by an error page. TanStack keeps
   * the last good data through a failed refetch, so having data is exactly the
   * condition for staying put.
   */
  if (loadError && !property) {
    return (
      <div className="max-w-3xl">
        <PageHeader title="Edit property" backHref={`/properties/${propertyId}`} />
        <ErrorState
          title="Could not load this property"
          action={<Button onClick={() => void refetch()}>Try again</Button>}
        >
          {loadError.message}
        </ErrorState>
      </div>
    );
  }

  if (isPending || !property) {
    return (
      <div className="max-w-3xl">
        <PageHeader title="Edit property" backHref={`/properties/${propertyId}`} />
        <SkeletonForm fields={3} label="Loading property" />
      </div>
    );
  }

  const extras = property.type_specific_fields ?? {};
  /** What is SAVED, not what is picked — `type` is already the user's choice. */
  const wasCommercial = property.type === 'commercial';
  /* Hoisted for the same reason as the two above: submit() is a closure and the
     narrowing from the `!property` guard does not reach inside it. */
  const savedRate = property.electricity_rate ?? null;
  const propertyName = property.name;

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();

    /*
     * Read the form before anything can await or unmount it, because the
     * electricity check below needs a typed value and not just the saved one.
     */
    const form = new FormData(event.currentTarget);

    /*
     * Moving a property off Commercial deletes its commercial terms, silently.
     * typeSpecific below starts empty and is only filled `if (type ===
     * 'commercial')`, so the update writes {} over whatever was stored — and by
     * the time Save is pressed the panel holding those fields has already been
     * unmounted by the type change, so the user cannot see what is about to go.
     * properties keeps no history of the column, so there is nothing to recover
     * it from afterwards.
     *
     * Asked here rather than on the dropdown, because switching type and
     * switching back is a normal thing to do while looking at a form and nothing
     * is lost until this update runs.
     *
     * Only when there is something to lose: a commercial property with all three
     * blank has nothing to warn about, and a dialog on every save is a dialog
     * nobody reads.
     */
    if (wasCommercial && type !== 'commercial') {
      const losing = [
        extras.cam_charges != null && String(extras.cam_charges).trim() !== ''
          ? `CAM charges of ${formatMoney(Number(extras.cam_charges))} a month`
          : null,
        String(extras.cam_terms ?? '').trim() !== '' ? 'the CAM terms' : null,
        String(extras.escalation_clause ?? '').trim() !== '' ? 'the escalation clause' : null,
      ].filter((item): item is string => item !== null);

      if (losing.length > 0) {
        const confirmed = window.confirm(
          `Changing this property to ${PROPERTY_TYPE_LABELS[type]} deletes its commercial terms: ${listSentence(losing)}. This cannot be undone. Save anyway?`,
        );
        if (!confirmed) return;
      }
    }

    /*
     * The electricity rate is the one field on this form that reaches past the
     * property row: changing it cascades to every active lease in the building
     * that was on the old figure (20260816000100_property_electricity_rate.sql).
     * Forty tenancies re-priced by a save is not something to do without saying
     * so, and clearing the box is worse than changing it — that removes the rate
     * from those leases entirely and switches the building's electricity billing
     * off.
     *
     * Asked here, and only when the number actually moves, for the same reason
     * the commercial warning above is: a dialog on every save is a dialog nobody
     * reads.
     */
    const rateTyped = String(form.get('electricity_rate') ?? '').trim();
    const nextRate = rateTyped === '' ? null : parseMoney(rateTyped);

    if (rateTyped !== '' && nextRate == null) {
      setError('That electricity rate does not look like a number. Enter it like 11 or 9.74.');
      return;
    }

    const currentRate = savedRate;
    if (nextRate !== currentRate) {
      const confirmed = window.confirm(
        nextRate == null
          ? `Clearing the default rate for ${propertyName} also clears the rate on active leases still on ${formatMoney(currentRate)} a unit. Leases with their own rates and past bills are unchanged. Save anyway?`
          : currentRate == null
            ? `Set the default electricity rate for new leases in ${propertyName} to ${formatMoney(nextRate)} a unit? Existing leases keep their rates, including leases without sub-metering. To start billing an existing lease, set its rate in Edit lease.`
            : `Changing the default rate to ${formatMoney(nextRate)} a unit updates every active lease in ${propertyName} on the old rate of ${formatMoney(currentRate)} a unit. Other leases and past bills are unchanged. Save anyway?`,
      );
      if (!confirmed) return;
    }

    setError(null);
    setBusy(true);

    const typeSpecific: Record<string, unknown> = {};
    if (type === 'commercial') {
      const cam = String(form.get('cam_charges') ?? '').trim();
      const camTerms = String(form.get('cam_terms') ?? '').trim();
      const escalation = String(form.get('escalation_clause') ?? '').trim();
      /*
       * Was `Number.isFinite(Number(cam))`, so a CAM charge typed as 12,000 —
       * which is how it is written — failed the test and was dropped from the
       * update entirely. The user saw "Saved" and the charge was gone. Silent
       * data loss on an edit screen is the worst kind.
       */
      const camAmount = parseMoney(cam);
      if (camAmount != null) typeSpecific.cam_charges = camAmount;
      if (camTerms) typeSpecific.cam_terms = camTerms;
      if (escalation) typeSpecific.escalation_clause = escalation;
    }

    const { error: updateError } = await createClient()
      .from('properties')
      .update({
        name: String(form.get('name') ?? '').trim(),
        type,
        address: String(form.get('address') ?? '').trim() || null,
        type_specific_fields: typeSpecific,
        electricity_rate: nextRate,
      })
      .eq('id', propertyId);

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }

    /*
     * Without this the user lands back on a page showing the old name and
     * address. keys.property is cached at STALE.masterData — five minutes — so
     * the rename they just made appears to have been ignored, and the obvious
     * next move is to make it again.
     */
    void queryClient.invalidateQueries({ queryKey: keys.property(propertyId) });
    void queryClient.invalidateQueries({ queryKey: keys.properties });

    /*
     * And "Coming up", which prints property_name on every row and caches for
     * ten minutes. Correcting a misspelling and then seeing the old spelling
     * still there reads as the save having been ignored.
     */
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });

    /*
     * And the "Start an agreement" pickers, which are their own cached list.
     *
     * keys.leaseFormOptions holds every unit and every tenant for the two
     * dropdowns on the new-lease form, at STALE.masterData — five minutes. It was
     * invalidated by nothing at all, so the workflow the app itself steers people
     * through (open Start an agreement, find the tenant missing, add them, come
     * back) returned to a cached dropdown that still omitted them. That is the
     * duplicate-tenant trap 20260803000500 widened RLS to prevent, reintroduced
     * on the client.
     */
    void queryClient.invalidateQueries({ queryKey: keys.leaseFormOptions });

    router.push(`/properties/${propertyId}`);
  }

  return (
    <div className="max-w-3xl">
      <PageHeader
        title="Edit property"
        breadcrumbs={[
          { label: 'Properties', href: '/properties' },
          { label: property.name, href: `/properties/${propertyId}` },
          { label: 'Edit' },
        ]}
        backHref={`/properties/${propertyId}`}
      />

      <Panel>
        <form onSubmit={submit} className="space-y-6">
          <Fieldset columns={2}>
            <Field label="Property name" required className="md:col-span-2">
              <TextInput name="name" defaultValue={property.name} required autoComplete="off" />
            </Field>

            <Field label="Type" required>
              <Select
                name="type"
                value={type}
                onChange={(e) => setPickedType(e.target.value as PropertyType)}
              >
                {(Object.keys(PROPERTY_TYPE_LABELS) as PropertyType[]).map((key) => (
                  <option key={key} value={key}>
                    {PROPERTY_TYPE_LABELS[key]}
                  </option>
                ))}
              </Select>
            </Field>

            <Field label="Address" className="md:col-span-2">
              <Textarea name="address" rows={2} defaultValue={property.address ?? ''} />
            </Field>

            <Field
              label="Price per electricity unit"
              className="md:col-span-2"
              hint="The rate every lease in this building is billed at. Changing it updates the agreements that are on the current rate, and becomes the default for new ones. Leave blank if this building is not sub-metered."
            >
              <TextInput
                name="electricity_rate"
                inputMode="decimal"
                placeholder="e.g. 11"
                defaultValue={property.electricity_rate != null ? String(property.electricity_rate) : ''}
              />
            </Field>
          </Fieldset>

          {type === 'commercial' ? (
            <div className="rounded-panel border border-line bg-sunken p-4">
              <Fieldset legend="Commercial terms" description="All optional." columns={2}>
                <Field label="CAM charges per month">
                  <TextInput
                    name="cam_charges"
                    inputMode="decimal"
                    defaultValue={extras.cam_charges != null ? String(extras.cam_charges) : ''}
                  />
                </Field>
                <Field label="Escalation clause">
                  <TextInput
                    name="escalation_clause"
                    defaultValue={String(extras.escalation_clause ?? '')}
                  />
                </Field>
                <Field label="CAM terms" className="md:col-span-2">
                  <Textarea name="cam_terms" rows={2} defaultValue={String(extras.cam_terms ?? '')} />
                </Field>
              </Fieldset>
            </div>
          ) : null}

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
