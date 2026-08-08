'use client';

import { useState } from 'react';
import {
  Badge,
  Button,
  EmptyState,
  ErrorNote,
  Field,
  InfoNote,
  Panel,
  Select,
  Table,
  Td,
  TextInput,
  Th,
  Tr,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatDate, formatMoney, parseMoney, parsePositiveMoney, todayISO } from '@/lib/format';
import { createClient } from '@/lib/supabase/client';
import {
  DEPOSIT_ENTRY_KIND_LABELS,
  DEPOSIT_STATUS_LABELS,
  PAYMENT_MODES,
  type DepositEntry,
  type DepositEntryKind,
  type LeaseDeposit,
} from '@/lib/types';

/*
 * The row as a noun phrase, for the confirmation below.
 *
 * Not DEPOSIT_ENTRY_KIND_LABELS: those are one-word column values ("Received"),
 * which read as a sentence only under the heading they sit in. A dialog has no
 * heading.
 */
const ENTRY_NOUNS: Record<DepositEntryKind, string> = {
  received: 'deposit received',
  deduction: 'deduction',
  refund: 'refund',
  adjustment: 'adjustment',
};

/**
 * The security deposit.
 *
 * Kept visibly apart from rent, because it is the opposite kind of money: the
 * landlord holds the tenant's, rather than the tenant owing the landlord's.
 * Nothing here touches the balance above, and a deposit receipt is never a rent
 * payment.
 *
 * Every figure shown is derived from the entries by get_lease_deposit(), so the
 * summary cannot drift from the ledger under it — which is the failure mode a
 * stored "deposit status" column would have had.
 *
 * Handed its figures rather than fetching them: get_lease_page() computes them
 * with the rest of the lease in one call.
 */
export function LeaseDepositPanel({
  leaseId,
  deposit,
  canManage,
  isOwnerAdmin,
  onChanged,
}: {
  leaseId: string;
  deposit: LeaseDeposit | null;
  canManage: boolean;
  isOwnerAdmin: boolean;
  onChanged: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const [adding, setAdding] = useState(false);
  const [removing, setRemoving] = useState<string | null>(null);

  /*
   * `removing` holds the id being deleted, so the row's own button can go quiet
   * while its request is in flight. Without it the button stayed live and a
   * second tap on a phone fired a second delete — harmless for the row that has
   * already gone, but the screen gave no sign either had been received.
   */
  async function remove(entry: DepositEntry) {
    if (removing) return;

    /*
     * Named, not "Are you sure?". Deleting an entry is silent and final:
     * get_lease_deposit derives every figure above from the entries that are
     * left, so a row removed by mistake leaves nothing on screen to say it was
     * ever there — the lease is simply recorded as holding a different amount.
     * The date and the amount are what let somebody check this against the
     * receipt in front of them before answering — so the figure is no longer
     * put through Math.abs(). A −5,000 adjustment and the +5,000 it reverses
     * are the same amount on the same day, and stripped of the sign this dialog
     * described both of them equally well. Not signedAmount(): only a negative
     * needs saying, and a '+' in front of every deposit received would read as
     * an instruction rather than a fact.
     */
    const confirmed = window.confirm(
      `Remove the ${formatMoney(Number(entry.amount))} ${ENTRY_NOUNS[entry.kind]} on ${formatDate(entry.occurred_on)}? This cannot be undone.`,
    );
    if (!confirmed) return;

    setError(null);
    setRemoving(entry.id);

    const { error: deleteError } = await createClient()
      .from('deposit_entries')
      .delete()
      .eq('id', entry.id);

    setRemoving(null);
    if (deleteError) {
      setError(friendlyDbError(deleteError.message));
      return;
    }
    onChanged();
  }

  return (
    <Panel
      title="Security deposit"
      description="Held separately from rent. Nothing here changes what the tenant owes."
      padded={false}
      actions={
        canManage && !adding ? (
          <Button variant="secondary" size="sm" onClick={() => setAdding(true)}>
            Record a movement
          </Button>
        ) : undefined
      }
      footer={
        adding ? (
          <AddDepositEntryForm
            leaseId={leaseId}
            onCancel={() => setAdding(false)}
            onSaved={() => {
              setAdding(false);
              onChanged();
            }}
          />
        ) : undefined
      }
    >
      {error ? (
        <div className="p-4">
          <ErrorNote>{error}</ErrorNote>
        </div>
      ) : null}

      {deposit === null ? (
        <div className="p-4">
          <EmptyState title="No deposit recorded">
            Nothing has been recorded against this lease&apos;s deposit yet.
          </EmptyState>
        </div>
      ) : (
        <>
          <div className="grid grid-cols-2 gap-x-4 gap-y-3 border-b border-line px-4 py-4 md:grid-cols-4 md:px-5">
            <Figure label="Agreed" value={deposit.agreed} />
            <Figure label="Received" value={deposit.received} />
            <Figure label="Currently held" value={deposit.held} strong />
            <div>
              <p className="text-sm text-ink-muted">Status</p>
              <p className="mt-1">
                <Badge
                  tone={
                    deposit.status === 'held'
                      ? 'paid'
                      : deposit.status === 'not_received'
                        ? 'overdue'
                        : deposit.status === 'part_received'
                          ? 'partial'
                          : 'neutral'
                  }
                >
                  {DEPOSIT_STATUS_LABELS[deposit.status]}
                </Badge>
              </p>
            </div>
          </div>

          {/* The case a status column could not express. */}
          {deposit.shortfall != null && deposit.shortfall > 0 ? (
            <div className="px-4 pt-4 md:px-5">
              <InfoNote>
                {formatMoney(deposit.shortfall)} of the agreed deposit has not been received.
              </InfoNote>
            </div>
          ) : null}

          {deposit.entries.length === 0 ? (
            <div className="p-4">
              <EmptyState title="Nothing recorded yet">
                Record the deposit when it arrives, and any deduction or refund when it happens, so
                the closing figure can be explained line by line.
              </EmptyState>
            </div>
          ) : (
            <>
              {/*
                Same rule as the rent ledger: what is sent is capped, what is
                held is not. A closing figure that does not add up from the lines
                above it reads as a bug unless the gap is named.
              */}
              {(deposit.entries_omitted ?? 0) > 0 ? (
                <div className="px-4 pt-4 md:px-5">
                  <p className="rounded-control border border-line bg-sunken px-3 py-2 text-sm text-ink-muted">
                    {deposit.entries.length === 1
                      ? 'Showing the most recent entry.'
                      : `Showing the ${deposit.entries.length} most recent entries.`}{' '}
                    {deposit.entries_omitted} older{' '}
                    {deposit.entries_omitted === 1 ? 'entry is' : 'entries are'} not shown, but the
                    figures above include {deposit.entries_omitted === 1 ? 'it' : 'them'}.
                  </p>
                </div>
              ) : null}

              <ul className="divide-y divide-line md:hidden">
                {deposit.entries.map((entry) => (
                  <li key={entry.id} className="px-4 py-3">
                    <div className="flex items-start justify-between gap-3">
                      <div className="min-w-0">
                        <p className="font-semibold text-ink">
                          {DEPOSIT_ENTRY_KIND_LABELS[entry.kind]}
                        </p>
                        <p className="numeric mt-0.5 text-sm text-ink-subtle">
                          {formatDate(entry.occurred_on)}
                          {entry.mode ? ` · ${entry.mode}` : ''}
                        </p>
                        {entry.reason ? (
                          <p className="mt-0.5 text-sm text-ink-muted">{entry.reason}</p>
                        ) : null}
                      </div>
                      <span className={`numeric shrink-0 font-semibold ${signClass(entry.kind)}`}>
                        {signedAmount(entry)}
                      </span>
                    </div>
                  </li>
                ))}
              </ul>

              <Table className="hidden md:table">
                <thead>
                  <Tr>
                    <Th>Date</Th>
                    <Th>What happened</Th>
                    <Th>Reason / mode</Th>
                    <Th align="right">Amount</Th>
                    {isOwnerAdmin ? (
                      <Th align="right">
                        <span className="sr-only">Actions</span>
                      </Th>
                    ) : null}
                  </Tr>
                </thead>
                <tbody>
                  {deposit.entries.map((entry) => (
                    <Tr key={entry.id}>
                      <Td className="numeric whitespace-nowrap text-ink">
                        {formatDate(entry.occurred_on)}
                      </Td>
                      <Td className="font-medium text-ink">
                        {DEPOSIT_ENTRY_KIND_LABELS[entry.kind]}
                      </Td>
                      <Td className="text-ink-muted">{entry.reason ?? entry.mode ?? '—'}</Td>
                      <Td align="right" className={`numeric font-semibold ${signClass(entry.kind)}`}>
                        {signedAmount(entry)}
                      </Td>
                      {isOwnerAdmin ? (
                        <Td align="right">
                          <Button
                            variant="ghost"
                            size="sm"
                            disabled={removing !== null}
                            onClick={() => void remove(entry)}
                          >
                            {removing === entry.id ? 'Removing…' : 'Remove'}
                          </Button>
                        </Td>
                      ) : null}
                    </Tr>
                  ))}
                </tbody>
              </Table>
            </>
          )}
        </>
      )}
    </Panel>
  );
}

function Figure({
  label,
  value,
  strong,
}: {
  label: string;
  value: number | null;
  strong?: boolean;
}) {
  return (
    <div>
      <p className="text-sm text-ink-muted">{label}</p>
      <p
        className={`numeric mt-1 ${
          strong ? 'text-lg font-semibold text-ink' : 'font-medium text-ink'
        }`}
      >
        {value == null ? '—' : formatMoney(value)}
      </p>
    </div>
  );
}

/**
 * The amount, signed the way it moves what is held.
 *
 * Received adds; deductions and refunds take away; an adjustment goes whichever
 * way it was recorded, which is the part this used to drop. Both row layouts
 * printed formatMoney(Math.abs(...)) under a prefix that was '' for adjustments,
 * so a −5,000 correction and the +5,000 it corrects were the same row on screen.
 * get_lease_deposit() sums adjustments signed into "Currently held", so the
 * ledger stopped explaining the figure above it — and a ledger that does not add
 * up is read as a bug in the total, not as a missing minus sign.
 */
function signedAmount(entry: DepositEntry) {
  const amount = Number(entry.amount);
  if (entry.kind === 'adjustment') {
    return `${amount < 0 ? '−' : '+'}${formatMoney(Math.abs(amount))}`;
  }
  return `${entry.kind === 'received' ? '+' : '−'}${formatMoney(Math.abs(amount))}`;
}

function signClass(kind: DepositEntryKind) {
  return kind === 'received' ? 'text-positive' : kind === 'adjustment' ? 'text-ink' : 'text-ink';
}

function AddDepositEntryForm({
  leaseId,
  onCancel,
  onSaved,
}: {
  leaseId: string;
  onCancel: () => void;
  onSaved: () => void;
}) {
  const [kind, setKind] = useState<DepositEntryKind>('received');
  const [amount, setAmount] = useState('');
  const [occurredOn, setOccurredOn] = useState(todayISO());
  const [reason, setReason] = useState('');
  const [mode, setMode] = useState<string>(PAYMENT_MODES[1]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const needsReason = kind === 'deduction';
  const showsMode = kind === 'received' || kind === 'refund';

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (busy) return;

    /*
     * setBusy FIRST, before the network round trip to getUser().
     *
     * The "Record it" button is disabled on `busy`, and busy was set after that
     * round trip — so on a slow connection the button stayed live for the whole
     * of it. deposit_entries has no unique constraint, so a second tap inserts a
     * SECOND receipt and inflates the deposit the lease is recorded as holding.
     * (record-reading survives the same ordering only because its (lease_id,
     * period_start) index catches the duplicate.)
     */
    setBusy(true);
    setError(null);

    /*
     * See parseMoney: a text field, so "3,00,000" arrives here and Number()
     * makes it NaN.
     *
     * An adjustment is the one kind that may be negative, and the hint under the
     * field says so in as many words. deposit_entries_amount_chk (20260731000300)
     * agrees: `amount <> 0` for an adjustment, `amount > 0` for everything else.
     * parsePositiveMoney rejects anything at or below zero, so the minus sign the
     * form asks for came back as "Enter the amount as a number, for example
     * 300000" — the only way to reduce what is held without calling it a
     * deduction or a refund was unreachable from the form that documents it.
     * Received, deduction and refund keep the stricter parser: a negative
     * receipt is a second spelling of a refund, which is exactly what the
     * constraint exists to prevent.
     */
    const value = kind === 'adjustment' ? parseMoney(amount) : parsePositiveMoney(amount);
    if (value == null) {
      setBusy(false);
      setError('Enter the amount as a number, for example 300000.');
      return;
    }
    // Only reachable for an adjustment — parsePositiveMoney has already turned a
    // zero into null above. A zero adjustment would fail the check constraint
    // with a message naming it, and it says nothing anyway.
    if (value === 0) {
      setBusy(false);
      setError('An adjustment cannot be zero. Use a minus sign to reduce what is held.');
      return;
    }

    const { data: session } = await createClient().auth.getUser();
    const userId = session.user?.id;
    if (!userId) {
      setBusy(false);
      setError('Your session has expired. Please sign in again.');
      return;
    }

    const { error: saveError } = await createClient().from('deposit_entries').insert({
      lease_id: leaseId,
      kind,
      amount: value,
      occurred_on: occurredOn,
      reason: reason.trim() || null,
      mode: showsMode ? mode : null,
      recorded_by: userId,
    });

    setBusy(false);
    if (saveError) {
      setError(friendlyDbError(saveError.message));
      return;
    }
    onSaved();
  }

  return (
    <form onSubmit={submit} className="space-y-4">
      <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
        <Field label="What happened" required>
          <Select value={kind} onChange={(e) => setKind(e.target.value as DepositEntryKind)}>
            <option value="received">Deposit received</option>
            <option value="deduction">Deduction from the deposit</option>
            <option value="refund">Refunded to the tenant</option>
            <option value="adjustment">Adjustment</option>
          </Select>
        </Field>

        <Field
          label="Amount"
          hint={kind === 'adjustment' ? 'Use a minus sign to reduce what is held.' : undefined}
          required
        >
          <TextInput
            inputMode="decimal"
            value={amount}
            onChange={(e) => setAmount(e.target.value)}
            required
          />
        </Field>

        <Field label="Date" required>
          <TextInput
            type="date"
            value={occurredOn}
            max={todayISO()}
            onChange={(e) => setOccurredOn(e.target.value)}
            required
          />
        </Field>

        {showsMode ? (
          <Field label="How">
            <Select value={mode} onChange={(e) => setMode(e.target.value)}>
              {PAYMENT_MODES.map((m) => (
                <option key={m} value={m}>
                  {m}
                </option>
              ))}
            </Select>
          </Field>
        ) : null}

        <Field
          label="Reason"
          hint={
            needsReason
              ? 'Required — this is the entry a tenant is most likely to query.'
              : 'Optional.'
          }
          required={needsReason}
          className="md:col-span-2"
        >
          <TextInput
            value={reason}
            onChange={(e) => setReason(e.target.value)}
            placeholder={needsReason ? 'e.g. Repainting' : ''}
            required={needsReason}
          />
        </Field>
      </div>

      {error ? <ErrorNote>{error}</ErrorNote> : null}

      <div className="flex gap-2">
        <Button type="submit" size="sm" disabled={busy}>
          {busy ? 'Saving…' : 'Record it'}
        </Button>
        <Button type="button" variant="ghost" size="sm" onClick={onCancel}>
          Cancel
        </Button>
      </div>
    </form>
  );
}
