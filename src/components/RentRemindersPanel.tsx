'use client';

import { useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Badge,
  Button,
  EmptyState,
  ErrorNote,
  Field,
  InfoNote,
  Panel,
  Table,
  Td,
  TextInput,
  Th,
  Tr,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatDate, formatMonthLong } from '@/lib/format';
import { STALE, keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import type { RentPeriod } from '@/lib/types';

/**
 * Rent, as a month and a tick.
 *
 * This system does not hold what rent is worth (20260822000700). So there is no
 * amount here, no balance and no arrears figure — only which months have been
 * raised and which of them somebody has said the money arrived for. Everything
 * that carries a rupee figure on this screen — electricity, CAM, the other
 * charges — lives in the panels above and is unaffected.
 *
 * The note is the one place a part payment can be written down. It is a memo:
 * nothing sums it, no balance reads it, and it never appears in the WhatsApp
 * reminder. That is the trade the owner chose knowingly — a tick records who
 * clicked and when, not how much arrived or on what date.
 */
/**
 * The rent months for one lease.
 *
 * Exported because the lease page's WhatsApp reminder needs the same list: a
 * message that quotes only the electricity total to somebody three months
 * behind on rent is a message they can screenshot. Same query key as the panel,
 * so mounting both costs one request.
 */
export function useRentPeriods(leaseId: string) {
  return useQuery({
    queryKey: keys.rentPeriods(leaseId),
    staleTime: STALE.money,
    queryFn: async (): Promise<RentPeriod[]> => {
      const { data: rows, error: readError } = await createClient()
        .from('rent_periods')
        .select('id, lease_id, period_start, period_end, due_date, settled_at, settled_by, note')
        .eq('lease_id', leaseId)
        .order('period_start', { ascending: false });

      if (readError) throw new Error(friendlyDbError(readError.message));
      return (rows ?? []) as RentPeriod[];
    },
  });
}

export function RentRemindersPanel({
  leaseId,
  canTick,
  isOwner,
}: {
  leaseId: string;
  /** Owner or the assigned manager. The database decides too — this hides a control they would be refused. */
  canTick: boolean;
  /** Un-ticking is owner-only: it removes a record of somebody saying the money came in. */
  isOwner: boolean;
}) {
  const queryClient = useQueryClient();
  const [busyId, setBusyId] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [noteFor, setNoteFor] = useState<string | null>(null);
  const [noteText, setNoteText] = useState('');

  const { data, isPending, error: loadError, refetch } = useRentPeriods(leaseId);

  /*
   * Refresh the chase list as well as this panel. Ticking a month is exactly the
   * act that should take somebody off the follow-up screen, and leaving that
   * cached would have the office chasing a tenant they have just marked paid.
   *
   * tenants and properties were missing here and are the same omission
   * MarkRentReceived documents: the tenant page carries its own
   * unpaid_rent_months from get_tenant_page, and the property month sheet prints
   * this fact as rent_received. Ticking a month on this panel used to leave both
   * of them showing it as owed.
   */
  function refresh() {
    void queryClient.invalidateQueries({ queryKey: keys.rentPeriods(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    void queryClient.invalidateQueries({ queryKey: keys.properties });
  }

  async function setSettled(period: RentPeriod, settled: boolean) {
    setError(null);
    setBusyId(period.id);

    /*
     * settled_by is deliberately not sent. enforce_rent_period_scope() fills it
     * from auth.uid() on the way in, and stamps settled_at with the database
     * clock, so a tick is always filed under the person who clicked it whatever
     * the client says — which is the whole evidentiary value of a tick, and it
     * is thin enough already.
     *
     * Ticking matches only a month that is still unticked, so a stale screen
     * cannot re-date a tick somebody else already made.
     */
    let write = createClient()
      .from('rent_periods')
      .update({ settled_at: settled ? new Date().toISOString() : null })
      .eq('id', period.id);
    if (settled) write = write.is('settled_at', null);
    const { data: updated, error: writeError } = await write.select('id');

    setBusyId(null);
    if (writeError) {
      setError(friendlyDbError(writeError.message));
      return;
    }
    if (settled && (updated ?? []).length === 0) {
      setError(`${formatMonthLong(period.period_start)} had already been marked received.`);
    }
    refresh();
  }

  async function saveNote(period: RentPeriod) {
    setError(null);
    setBusyId(period.id);

    const { error: writeError } = await createClient()
      .from('rent_periods')
      .update({ note: noteText.trim() || null })
      .eq('id', period.id);

    setBusyId(null);
    if (writeError) {
      setError(friendlyDbError(writeError.message));
      return;
    }
    setNoteFor(null);
    setNoteText('');
    refresh();
  }

  if (loadError) {
    return (
      <Panel title="Rent">
        <ErrorNote>
          {loadError.message}{' '}
          <button type="button" className="underline" onClick={() => void refetch()}>
            Try again
          </button>
        </ErrorNote>
      </Panel>
    );
  }

  const periods = data ?? [];
  const outstanding = periods.filter((p) => !p.settled_at).length;

  return (
    <Panel
      title="Rent"
      description="Which months have been raised, and which have been received. The rent amount is not held here."
    >
      {error ? <ErrorNote>{error}</ErrorNote> : null}

      {isPending ? (
        <p className="text-ink-muted text-sm">Loading…</p>
      ) : periods.length === 0 ? (
        <EmptyState title="No rent months raised yet">
          Months appear here on their due day, once the nightly job has run.
        </EmptyState>
      ) : (
        <>
          {outstanding > 0 ? (
            <InfoNote>
              {outstanding === 1
                ? 'One month is still outstanding.'
                : `${outstanding} months are still outstanding.`}{' '}
              The reminder message names them without quoting a figure — the tenant knows their own
              rent.
            </InfoNote>
          ) : null}

          <Table>
            <thead>
              <Tr>
                <Th>Month</Th>
                <Th>Due</Th>
                <Th>Status</Th>
                <Th>Note</Th>
                <Th> </Th>
              </Tr>
            </thead>
            <tbody>
              {periods.map((period) => {
                const settled = period.settled_at != null;
                const busy = busyId === period.id;
                return (
                  <Tr key={period.id}>
                    <Td>{formatMonthLong(period.period_start)}</Td>
                    <Td>{formatDate(period.due_date)}</Td>
                    <Td>
                      {settled ? (
                        <Badge tone="paid">Received</Badge>
                      ) : (
                        <Badge tone="overdue">Outstanding</Badge>
                      )}
                    </Td>
                    <Td>
                      {noteFor === period.id ? (
                        <Field label="Note">
                          <TextInput
                            value={noteText}
                            onChange={(e) => setNoteText(e.target.value)}
                            placeholder="e.g. paid 30,000 in cash on the 3rd"
                            autoFocus
                          />
                        </Field>
                      ) : (
                        <span className="text-ink-muted text-sm">{period.note ?? '—'}</span>
                      )}
                    </Td>
                    <Td>
                      <div className="flex flex-wrap gap-2 justify-end">
                        {noteFor === period.id ? (
                          <>
                            <Button
                              type="button"
                              disabled={busy}
                              onClick={() => void saveNote(period)}
                            >
                              {busy ? 'Saving…' : 'Save note'}
                            </Button>
                            <Button
                              type="button"
                              variant="ghost"
                              onClick={() => {
                                setNoteFor(null);
                                setNoteText('');
                              }}
                            >
                              Cancel
                            </Button>
                          </>
                        ) : (
                          <>
                            {canTick && !settled ? (
                              <Button
                                type="button"
                                disabled={busy}
                                onClick={() => void setSettled(period, true)}
                              >
                                {busy ? 'Saving…' : 'Rent received'}
                              </Button>
                            ) : null}
                            {isOwner && settled ? (
                              <Button
                                type="button"
                                variant="ghost"
                                disabled={busy}
                                onClick={() => void setSettled(period, false)}
                              >
                                Undo
                              </Button>
                            ) : null}
                            {canTick ? (
                              <Button
                                type="button"
                                variant="ghost"
                                onClick={() => {
                                  setNoteFor(period.id);
                                  setNoteText(period.note ?? '');
                                }}
                              >
                                {period.note ? 'Edit note' : 'Add note'}
                              </Button>
                            ) : null}
                          </>
                        )}
                      </div>
                    </Td>
                  </Tr>
                );
              })}
            </tbody>
          </Table>
        </>
      )}
    </Panel>
  );
}
