'use client';

import { useRouter } from 'next/navigation';
import { useQueryClient } from '@tanstack/react-query';
import { useState } from 'react';
import { keys } from '@/lib/query';
import { createTenant } from '../actions';
import {
  Button,
  ErrorNote,
  Field,
  Fieldset,
  FormActions,
  PageHeader,
  Panel,
  TextInput,
} from '@/components/ui';

export default function NewTenantPage() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    // Same re-entry guard as properties/new and the deposit panel: a submit
    // already in flight owns the form.
    if (busy) return;

    setError(null);
    setBusy(true);

    const result = await createTenant(new FormData(event.currentTarget));

    if (!result.ok) {
      setBusy(false);
      setError(result.error);
      return;
    }
    // Same reason as properties/new: a Server Action with no revalidatePath, and
    // a cached directory that would otherwise not show the new tenant.
    void queryClient.invalidateQueries({ queryKey: keys.tenants });

    /*
     * And the new-lease pickers. This is the path that matters most: a tenant is
     * very often created BECAUSE the "Start an agreement" dropdown did not have
     * them, and that dropdown is cached for five minutes under its own key which
     * nothing used to invalidate. Coming back to it and still not finding them is
     * how somebody adds the same tenant twice.
     */
    void queryClient.invalidateQueries({ queryKey: keys.leaseFormOptions });

    /*
     * `busy` stays true through the push — see the longer note in
     * properties/new. `tenants` has an index on phone but no unique constraint,
     * so the second tap during a slow client-side navigation is accepted: two
     * tenant rows for one person, each with its own Drive folder, and from then
     * on the lease, the payments and the paperwork can be attached to different
     * halves of the same tenant.
     */
    // The warning code, not the text — see the note in properties/new/page.tsx.
    router.push(
      `/tenants/${result.id}${result.warningCode ? `?drive_warning=${result.warningCode}` : ''}`,
    );
  }

  return (
    <div className="max-w-2xl">
      <PageHeader
        title="Add a tenant"
        subtitle="Give them a lease afterwards, from the unit on its property page."
        breadcrumbs={[{ label: 'Tenants', href: '/tenants' }, { label: 'Add a tenant' }]}
        backHref="/tenants"
      />

      <Panel>
        <form onSubmit={submit} className="space-y-6">
          <Fieldset columns={2}>
            <Field label="Tenant name" required className="md:col-span-2">
              <TextInput
                name="name"
                required
                autoFocus
                autoComplete="off"
                placeholder="Full name or business name"
              />
            </Field>

            <Field
              label="Mobile number"
              hint="Used for WhatsApp reminders. A 10-digit number is fine."
              required
            >
              <TextInput name="phone" type="tel" inputMode="tel" required placeholder="98765 43210" />
            </Field>

            <Field label="Email" hint="Optional.">
              <TextInput name="email" type="email" inputMode="email" autoCapitalize="none" />
            </Field>
          </Fieldset>

          {error ? <ErrorNote>{error}</ErrorNote> : null}

          <FormActions>
            <Button type="button" variant="ghost" onClick={() => router.back()}>
              Cancel
            </Button>
            <Button type="submit" disabled={busy}>
              {busy ? 'Saving…' : 'Save tenant'}
            </Button>
          </FormActions>
        </form>
      </Panel>
    </div>
  );
}
