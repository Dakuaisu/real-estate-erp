'use client';

import { useParams, useSearchParams } from 'next/navigation';
import { useQuery } from '@tanstack/react-query';
import {
  useCanLogPayments,
  useCanManagePortfolio,
  useCanUploadDocuments,
} from '@/components/AppShell';
import { DocumentPanel } from '@/components/DocumentPanel';
import { WhatsAppLink } from '@/components/WhatsAppButton';
import { SkeletonDetail } from '@/components/skeletons';
import {
  Badge,
  Button,
  ButtonLink,
  Card,
  DetailList,
  EmptyState,
  ErrorState,
  InfoNote,
  PageHeader,
  Panel,
  StatBlock,
} from '@/components/ui';
import { formatDate, formatMoney, ordinal } from '@/lib/format';
import { formatIndianPhone } from '@/lib/phone';
import { driveWarningMessage } from '@/lib/drive-warning';
import { keys } from '@/lib/query';
import { rpc } from '@/lib/rpc';
import type { TenantPage } from '@/lib/types';

/**
 * Tenant record. Leases carry the money, so they lead; contact details and
 * documents sit in the side column.
 *
 * Balances are per lease, never pooled across a tenant who holds more than one
 * (Build Spec Section 13), so each lease shows its own figure.
 */
export default function TenantDetailPage() {
  const params = useParams<{ id: string }>();
  const searchParams = useSearchParams();
  const tenantId = params.id;
  const canLogPayments = useCanLogPayments();
  const canManage = useCanManagePortfolio();
  const canUploadDocuments = useCanUploadDocuments();

  /*
   * One call, not one per lease.
   *
   * This screen used to fetch the tenant, then their leases, then call
   * get_lease_balance() once for every lease it found. That is fine at one or
   * two leases and an N+1 for a commercial tenant holding a dozen units — and it
   * was buying a per-period FIFO walk that nothing here displays. The only two
   * numbers shown are the outstanding total and any credit, and both are plain
   * aggregates the database can compute in the same pass as the leases.
   */
  const { data, error, isPending, refetch } = useQuery({
    queryKey: keys.tenant(tenantId),
    queryFn: () => rpc<TenantPage | null>('get_tenant_page', { p_tenant_id: tenantId }),
  });

  const tenant = data?.tenant ?? null;
  const leases = data?.leases ?? null;

  if (isPending) {
    return (
      <>
        <PageHeader title="Tenant" backHref="/tenants" />
        <SkeletonDetail label="Loading tenant" />
      </>
    );
  }

  // A read that failed is not a tenant that does not exist. See the note on the
  // same branch in leases/[id]/page.tsx.
  if (error) {
    return (
      <>
        <PageHeader
          title="Tenant"
          breadcrumbs={[{ label: 'Tenants', href: '/tenants' }, { label: 'Tenant' }]}
          backHref="/tenants"
        />
        {/*
          The message as thrown, not mapped a second time. lib/rpc raises through
          friendlyDbError already, so running it again feeds a sentence it has
          never seen back into itself — and almost every readable message it had
          just produced came back out as "Something went wrong (ref …)".
        */}
        <ErrorState
          title="Could not load this tenant"
          action={<Button onClick={() => void refetch()}>Try again</Button>}
        >
          {error.message}
        </ErrorState>
      </>
    );
  }

  if (!tenant) {
    return (
      <>
        <PageHeader
          title="Tenant not found"
          breadcrumbs={[{ label: 'Tenants', href: '/tenants' }, { label: 'Not found' }]}
          backHref="/tenants"
        />
        <EmptyState title="Not available">
          This tenant either does not exist or is not one of yours.
        </EmptyState>
      </>
    );
  }

  const totalOwed = (leases ?? []).reduce(
    (sum, lease) => sum + Number(lease.total_outstanding),
    0,
  );

  return (
    <>
      <PageHeader
        title={tenant.name}
        breadcrumbs={[{ label: 'Tenants', href: '/tenants' }, { label: tenant.name }]}
        backHref="/tenants"
        subtitle={
          <a href={`tel:${tenant.phone}`} className="numeric rounded-sm hover:text-ink">
            {formatIndianPhone(tenant.phone)}
          </a>
        }
        actions={
          <div className="flex items-center gap-2">
            {/*
              A mistyped mobile number used to be permanent, and it is the one
              field in this record that silently breaks something: every WhatsApp
              reminder is addressed by it. tenants_update has always allowed the
              correction; there was simply nowhere to make it.
            */}
            {canManage ? (
              <ButtonLink href={`/tenants/${tenant.id}/edit`} variant="secondary" size="sm">
                Edit
              </ButtonLink>
            ) : null}
            {/*
              One statement, covering every agreement this tenant holds. The page
              itself chooses between a single month and everything still pending,
              which is why there is no second button for the other one.
            */}
            <ButtonLink href={`/tenants/${tenant.id}/statement`} variant="secondary" size="sm">
              Statement
            </ButtonLink>
            <a
              href={`tel:${tenant.phone}`}
              className="inline-flex min-h-11 items-center justify-center rounded-control border border-line bg-surface px-3.5 text-sm font-medium text-ink shadow-panel transition-colors hover:bg-sunken md:min-h-9"
            >
              Call
            </a>
          </div>
        }
      />

      <div className="space-y-4">
        {/* Looked up from a code — see the note on the property page. */}
        {driveWarningMessage(searchParams.get('drive_warning'), 'tenant') ? (
          <InfoNote>{driveWarningMessage(searchParams.get('drive_warning'), 'tenant')}</InfoNote>
        ) : null}
      </div>

      <div className="mt-4 grid gap-5 lg:grid-cols-[minmax(0,1fr)_22.5rem] lg:items-start">
        <div className="space-y-5">
          <h2 className="sr-only">Leases</h2>

          {leases === null ? null : leases.length === 0 ? (
            /*
              Almost everybody who reaches this state has just added the tenant —
              tenants/new sends them straight here — and a tenant is added in
              order to give them a lease. "Add one from the unit on its property
              page" was directions to a screen this one can simply open.

              No tenant is passed in the link: leases/new presets a unit from
              ?unitId and picks the tenant from its own dropdown, so there is
              nothing to hand it.
            */
            <EmptyState
              title="No lease yet"
              action={canManage ? <ButtonLink href="/leases/new">Add a lease</ButtonLink> : undefined}
            >
              This tenant does not have a lease. Adding one links them to a unit and sets the
              rent charged each month.
            </EmptyState>
          ) : (
            leases.map((lease) => {
              const outstanding = Number(lease.total_outstanding);
              const credit = Number(lease.credit);
              const owes = outstanding > 0;
              const propertyName = lease.property_name;

              return (
                <Card key={lease.id} className="p-5">
                  <div className="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
                    <div className="min-w-0">
                      <p className="truncate font-semibold text-ink">
                        {lease.unit_label} · {propertyName}
                      </p>
                      <p className="numeric mt-0.5 text-sm text-ink-muted">
                        {formatMoney(lease.rent_amount)} on the {ordinal(lease.due_day)} of the month
                      </p>
                    </div>
                    {lease.status === 'ended' ? <Badge tone="neutral">Ended</Badge> : null}
                  </div>

                  <div className="mt-4 border-t border-line pt-4">
                    <StatBlock
                        size="md"
                        label={owes ? 'Amount due now' : 'Balance'}
                        value={owes ? formatMoney(outstanding) : 'Nothing due'}
                        tone={owes ? 'overdue' : 'paid'}
                        hint={
                          owes && lease.expected_payment_date ? (
                            <span className="numeric">
                              Expected by {formatDate(lease.expected_payment_date)}
                            </span>
                          ) : !owes && credit > 0 ? (
                            <span>
                              {formatMoney(credit)} paid in advance — used against next month
                              automatically.
                            </span>
                          ) : undefined
                        }
                      />
                  </div>

                  <div className="mt-4 flex flex-col gap-2 sm:flex-row">
                    {owes ? (
                      <span className="sm:w-auto">
                        <WhatsAppLink
                          full
                          context={{
                            tenantName: tenant.name,
                            tenantPhone: tenant.phone,
                            propertyName,
                            unitLabel: lease.unit_label,
                            totalOutstanding: outstanding,
                            // The reminder falls back to the expected date when
                            // there is no oldest-unpaid date to quote, which is
                            // the case here: this screen deals in totals, and
                            // the per-period walk lives on the lease itself.
                            oldestUnpaidDueDate: null,
                            expectedPaymentDate: lease.expected_payment_date,
                          }}
                        />
                      </span>
                    ) : null}
                    {canLogPayments ? (
                      <ButtonLink href={`/leases/${lease.id}/log-payment`}>Log payment</ButtonLink>
                    ) : null}
                    <ButtonLink href={`/leases/${lease.id}`} variant="secondary">
                      Lease details
                    </ButtonLink>
                  </div>
                </Card>
              );
            })
          )}
        </div>

        <aside className="space-y-5">
          <Panel title="Contact details">
            <DetailList
              items={[
                { label: 'Name', value: tenant.name },
                {
                  label: 'Mobile',
                  value: (
                    <a href={`tel:${tenant.phone}`} className="numeric rounded-sm hover:underline">
                      {formatIndianPhone(tenant.phone)}
                    </a>
                  ),
                },
                { label: 'Email', value: tenant.email ?? '—' },
                {
                  label: 'Leases',
                  value: leases ? String(leases.length) : '—',
                },
                ...(leases && leases.length > 1
                  ? [{ label: 'Owed across all leases', value: formatMoney(totalOwed) }]
                  : []),
              ]}
            />
          </Panel>

          <DocumentPanel
            entityType="tenant"
            entityId={tenant.id}
            driveFolderId={tenant.drive_folder_id}
            canUpload={canUploadDocuments}
          />
        </aside>
      </div>
    </>
  );
}
