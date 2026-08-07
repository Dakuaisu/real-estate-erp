'use client';

import { useRouter } from 'next/navigation';
import { useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { keys } from '@/lib/query';
import { createProperty } from '../actions';
import {
  Button,
  ErrorNote,
  Field,
  Fieldset,
  FormActions,
  PageHeader,
  Panel,
  Select,
  Textarea,
  TextInput,
} from '@/components/ui';
import { PROPERTY_TYPE_LABELS, type PropertyType } from '@/lib/types';

/**
 * Short form on purpose (Build Spec Section 7.1): only fields used elsewhere in
 * the app. The commercial terms group appears for commercial properties only, so
 * the residential case stays three fields long.
 *
 * A form is a single task, so it stays a readable column even on a wide screen —
 * fields pair up into two columns only where that genuinely helps comprehension.
 */
export default function NewPropertyPage() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [type, setType] = useState<PropertyType>('residential');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    // A submit already in flight owns the form — the same re-entry guard the
    // deposit panel's form opens with. The disabled button is what stops the
    // second tap; this catches a submit that arrives by any other route once
    // `busy` has rendered, and costs a line.
    if (busy) return;

    setError(null);
    setBusy(true);

    const result = await createProperty(new FormData(event.currentTarget));

    if (!result.ok) {
      setBusy(false);
      setError(result.error);
      return;
    }
    /*
     * createProperty is a Server Action with no revalidatePath, and keys.properties
     * is cached at STALE.masterData — five minutes. Without this the property the
     * user just created is missing from /properties, which reads as the save
     * having failed.
     */
    void queryClient.invalidateQueries({ queryKey: keys.properties });

    /*
     * `busy` stays true through the push — cleared only on the failure path
     * above.
     *
     * router.push is a client-side navigation that fetches the new route before
     * it paints, which on 4G is seconds of a screen that still shows this form
     * with a live "Save property" button. `properties` has no unique constraint,
     * so a second tap does not fail: it creates a second property AND a second
     * Google Drive folder, because ensureEntityFolder names the folder after the
     * new record's id and therefore cannot recognise it as the same building.
     * Two properties, two folders, and the documents for one building split
     * between them.
     *
     * Not "the same as the other forms" — record-reading and leases/new both
     * clear it before navigating too. record-reading survives that only because
     * its (lease_id, period_start) unique index refuses the duplicate, and
     * log-payment never navigates at all. This form has neither protection.
     */
    /*
     * The warning TEXT, not a flag.
     *
     * createProperty composes three different sentences — the folder was made
     * but the link could not be stored; Drive needs reconnecting; a generic
     * failure — and this threw all three away, leaving the property page to
     * render one fixed line saying the folder "will be created the first time a
     * document is uploaded". For an expired refresh token that is false, and
     * actions.ts says so in its own comment. A refresh token minted while the
     * OAuth consent screen is still in Testing lasts seven days, so that is the
     * most likely Drive failure in the first fortnight — and the app would have
     * told staff to ignore it.
     */
    /*
     * The CODE, not the sentence. Passing the text let anybody who could get a
     * staff member to open a link choose the words inside a banner the app
     * vouches for. lib/drive-warning.ts holds the wording and the reasoning.
     */
    router.push(
      `/properties/${result.id}${result.warningCode ? `?drive_warning=${result.warningCode}` : ''}`,
    );
  }

  return (
    <div className="max-w-3xl">
      <PageHeader
        title="Add a property"
        subtitle="You can add units and leases once the property exists."
        breadcrumbs={[{ label: 'Properties', href: '/properties' }, { label: 'Add a property' }]}
        backHref="/properties"
      />

      <Panel>
        <form onSubmit={submit} className="space-y-6" noValidate={false}>
          <Fieldset columns={2}>
            <Field label="Property name" required className="md:col-span-2">
              <TextInput
                name="name"
                required
                autoFocus
                autoComplete="off"
                placeholder="e.g. Andheri Residency"
              />
            </Field>

            <Field label="Type" required>
              <Select
                name="type"
                value={type}
                onChange={(e) => setType(e.target.value as PropertyType)}
              >
                {(Object.keys(PROPERTY_TYPE_LABELS) as PropertyType[]).map((key) => (
                  <option key={key} value={key}>
                    {PROPERTY_TYPE_LABELS[key]}
                  </option>
                ))}
              </Select>
            </Field>

            <Field label="Address" hint="Area and city is enough." className="md:col-span-2">
              <Textarea name="address" rows={2} placeholder="Area, city" />
            </Field>
          </Fieldset>

          {type === 'commercial' ? (
            <div className="rounded-panel border border-line bg-sunken p-4">
              <Fieldset
                legend="Commercial terms"
                description="All optional. Recorded against the property for reference."
                columns={2}
              >
                <Field label="CAM charges per month">
                  <TextInput name="cam_charges" inputMode="decimal" placeholder="e.g. 12000" />
                </Field>
                <Field label="Escalation clause">
                  <TextInput name="escalation_clause" placeholder="e.g. 10% every 3 years" />
                </Field>
                <Field label="CAM terms" className="md:col-span-2">
                  <Textarea name="cam_terms" rows={2} placeholder="How CAM is calculated or billed" />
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
              {busy ? 'Saving…' : 'Save property'}
            </Button>
          </FormActions>
        </form>
      </Panel>
    </div>
  );
}
