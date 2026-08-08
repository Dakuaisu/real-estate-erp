'use client';

import Link from 'next/link';
import { Badge, Panel } from '@/components/ui';
import { formatDate, formatMoney } from '@/lib/format';
import { RENEWAL_STATUS_LABELS, type AgreementHistoryRow } from '@/lib/types';

/**
 * Every agreement this unit has had, newest first.
 *
 * This panel is the visible half of the decision that a renewal creates a new
 * lease row rather than editing the old one. Because the rent periods, payments
 * and deposit entries stay attached to the agreement they happened under, each
 * row here still has its own true history — including arrears that were never
 * settled, which remain against the agreement that incurred them instead of
 * following the tenant into a term that had not started.
 *
 * Handed its rows rather than fetching them: they arrive with the rest of the
 * lease in a single call, so this panel costs nothing to render.
 */
export function LeaseHistoryPanel({
  rows,
  currentLeaseId,
}: {
  rows: AgreementHistoryRow[];
  currentLeaseId: string;
}) {
  // One agreement is not a history, it is just this lease.
  if (rows.length <= 1) return null;

  return (
    <Panel
      title="Agreement history"
      description="Every agreement on this unit. Nothing is overwritten when one is renewed or replaced."
      padded={false}
    >
      <ol className="divide-y divide-line">
          {rows.map((row) => {
            const isCurrent = row.id === currentLeaseId;
            const term =
              row.start_date || row.end_date
                ? `${row.start_date ? formatDate(row.start_date) : 'Start not recorded'} — ${
                    row.end_date ? formatDate(row.end_date) : 'open ended'
                  }`
                : 'No dates recorded';

            return (
              <li key={row.id} className="px-4 py-3 md:px-5">
                <div className="flex flex-wrap items-start justify-between gap-x-4 gap-y-2">
                  <div className="min-w-0">
                    <p className="flex flex-wrap items-center gap-2">
                      {isCurrent ? (
                        <span className="font-semibold text-ink">
                          {row.tenants?.name ?? 'Tenant'}
                        </span>
                      ) : (
                        <Link
                          href={`/leases/${row.id}`}
                          className="rounded-sm font-semibold text-ink hover:text-accent hover:underline"
                        >
                          {row.tenants?.name ?? 'Tenant'}
                        </Link>
                      )}
                      {isCurrent ? <Badge tone="info">You are here</Badge> : null}
                      {row.status === 'active' ? (
                        <Badge tone="paid">Active</Badge>
                      ) : (
                        <Badge tone="neutral">
                          {row.renewal_status === 'not_started'
                            ? 'Ended'
                            : RENEWAL_STATUS_LABELS[row.renewal_status]}
                        </Badge>
                      )}
                      {row.renewed_from_lease_id ? (
                        <Badge tone="neutral">Renewal</Badge>
                      ) : null}
                    </p>
                    <p className="numeric mt-0.5 text-sm text-ink-muted">{term}</p>
                  </div>
                  <span className="numeric font-medium text-ink">
                    {formatMoney(row.rent_amount)}
                    <span className="text-sm font-normal text-ink-subtle"> a month</span>
                  </span>
                </div>

                {/*
                  Below the row rather than inside it: this is a sentence, and
                  putting a sentence in a flex column pushes the rent onto its
                  own line. It matters because a term that was cut short shows an
                  end date nobody signed up to — and because moving that date is
                  what destroys the one that was agreed, so this text is the only
                  place it survives.
                */}
                {row.termination_reason ? (
                  <p className="mt-1.5 text-sm text-ink-subtle">{row.termination_reason}</p>
                ) : null}
              </li>
            );
          })}
      </ol>
    </Panel>
  );
}
