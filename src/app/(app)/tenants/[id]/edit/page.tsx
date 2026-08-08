'use client';

import { useParams, useRouter } from 'next/navigation';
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
  PageHeader,
  Panel,
  TextInput,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { normaliseIndianPhone } from '@/lib/phone';
import { keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import { createClient } from '@/lib/supabase/client';
import type { TenantPage } from '@/lib/types';

/**
 * Edit a tenant's name, mobile number and email.
 *
 * Until this screen existed a tenant could be created and never corrected, and
 * the field that matters most is the one most easily mistyped: every WhatsApp
 * reminder in this app is addressed by the stored number, so one wrong digit
 * meant that tenant could never be chased again, for the life of the record.
 *
 * Who may do it is the tenants_update policy's business, not this page's —
 * owner/admin anywhere, a property manager on a tenant they created or can
 * reach. A manager who tries it on somebody else's tenant is refused by the
 * database, and the refusal arrives as the message below.
 *
 * Nothing about the Drive folder is touched: the folder name carries the record
 * id, so a rename here leaves it findable and needs no Drive write.
 */
export default function EditTenantPage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const tenantId = params.id;
  const queryClient = useQueryClient();

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  /*
   * The same key and the same call the tenant page makes, so arriving here from
   * that page finds the record already in the cache and the form draws with no
   * wait at all. It also means one shape lives under one key: a second query
   * that returned something narrower would leave whichever screen mounted last
   * holding a value the other cannot read.
   *
   * get_tenant_page fetches the leases too, which this form does not use. That
   * is the price of the shared key, and it is the cheaper half of the bargain —
   * the alternative is a cold read of data that was already in memory.
   */
  const {
    data,
    error: loadError,
    isPending,
    refetch,
  } = useQuery({
    queryKey: keys.tenant(tenantId),
    queryFn: () => rpc<TenantPage | null>('get_tenant_page', { p_tenant_id: tenantId }),
  });

  const tenant = data?.tenant ?? null;

  /*
   * Only when there is nothing to show. This screen refetches on window focus,
   * and a field worker who tabs away on a bad connection and comes back must not
   * find the form they were filling in replaced by an error page. TanStack keeps
   * the last good data through a failed refetch, so having data is exactly the
   * condition for staying put.
   */
  if (loadError && !tenant) {
    return (
      <div className="max-w-2xl">
        <PageHeader title="Edit tenant" backHref={`/tenants/${tenantId}`} />
        <ErrorState
          title="Could not load this tenant"
          action={<Button onClick={() => void refetch()}>Try again</Button>}
        >
          {loadError.message}
        </ErrorState>
      </div>
    );
  }

  if (isPending) {
    return (
      <div className="max-w-2xl">
        <PageHeader title="Edit tenant" backHref={`/tenants/${tenantId}`} />
        <SkeletonForm fields={3} label="Loading tenant" />
      </div>
    );
  }

  /*
   * A separate branch from the skeleton, unlike properties/[id]/edit, because
   * get_tenant_page ANSWERS null for a tenant that is not visible rather than
   * failing. Folding the two together would leave a skeleton spinning for ever
   * on a link to somebody else's tenant. Same wording as the tenant page: not
   * found and not yours are deliberately indistinguishable.
   */
  if (!tenant) {
    return (
      <div className="max-w-2xl">
        <PageHeader
          title="Tenant not found"
          breadcrumbs={[{ label: 'Tenants', href: '/tenants' }, { label: 'Not found' }]}
          backHref="/tenants"
        />
        <EmptyState title="Not available">
          This tenant either does not exist or is not one of yours.
        </EmptyState>
      </div>
    );
  }

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setBusy(true);

    const form = new FormData(event.currentTarget);
    const name = String(form.get('name') ?? '').trim();
    const email = String(form.get('email') ?? '').trim();

    // The same guard the create action applies. `required` stops an empty box,
    // not a box holding three spaces, and editing must not be a way to reach a
    // state that adding a tenant refuses.
    if (!name) {
      setBusy(false);
      setError('Please enter the tenant name.');
      return;
    }

    /*
     * Normalised to E.164 before it is stored, exactly as createTenant does it,
     * because that is the form WhatsApp needs and staff in the field type ten
     * digits. Checked here rather than left to tenants_phone_e164_chk so the
     * answer is a sentence about mobile numbers instead of a constraint name,
     * and so it arrives before the round trip.
     */
    const phone = normaliseIndianPhone(String(form.get('phone') ?? ''));
    if (!phone) {
      setBusy(false);
      setError(
        'Enter a valid mobile number — 10 digits, or with country code like +919876543210.',
      );
      return;
    }

    const { error: updateError } = await createClient()
      .from('tenants')
      .update({ name, phone, email: email || null })
      .eq('id', tenantId);

    setBusy(false);
    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }

    /*
     * The same key tenants/new invalidates, and it covers both screens: keys.
     * tenants is a PREFIX of keys.tenant(id) on purpose (see lib/query.ts), so
     * this clears the directory and the tenant's own page in one. Without it the
     * user lands back on a page still showing the number they just corrected.
     */
    void queryClient.invalidateQueries({ queryKey: keys.tenants });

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

    /*
     * The phone number is why this screen exists, and it is copied into two
     * other payloads: get_follow_up_today returns tenant_phone for the
     * dashboard's Call and WhatsApp buttons, and the lease page carries
     * lease.tenants.phone. Invalidating only the tenant keys would leave a
     * manager who has just corrected a wrong number sending the reminder to
     * the old one for another thirty seconds — which is the exact failure
     * this route was added to end.
     */
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.leasesAll });

    // And "Coming up", whose detail column is built as tenant_name · unit_label.
    void queryClient.invalidateQueries({ queryKey: keys.upcomingAll });

    router.push(`/tenants/${tenantId}`);
  }

  return (
    <div className="max-w-2xl">
      <PageHeader
        title="Edit tenant"
        breadcrumbs={[
          { label: 'Tenants', href: '/tenants' },
          { label: tenant.name, href: `/tenants/${tenantId}` },
          { label: 'Edit' },
        ]}
        backHref={`/tenants/${tenantId}`}
      />

      <Panel>
        <form onSubmit={submit} className="space-y-6">
          <Fieldset columns={2}>
            <Field label="Tenant name" required className="md:col-span-2">
              <TextInput
                name="name"
                defaultValue={tenant.name}
                required
                autoComplete="off"
                placeholder="Full name or business name"
              />
            </Field>

            <Field
              label="Mobile number"
              hint="Used for WhatsApp reminders. A 10-digit number is fine."
              required
            >
              <TextInput
                name="phone"
                type="tel"
                inputMode="tel"
                defaultValue={tenant.phone}
                required
                placeholder="98765 43210"
              />
            </Field>

            <Field label="Email" hint="Optional.">
              <TextInput
                name="email"
                type="email"
                inputMode="email"
                autoCapitalize="none"
                defaultValue={tenant.email ?? ''}
              />
            </Field>
          </Fieldset>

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
