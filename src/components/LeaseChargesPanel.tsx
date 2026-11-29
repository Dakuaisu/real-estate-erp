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
  TextInput,
  ToggleChip,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatMoney, formatPeriod, parsePositiveMoney, todayISO } from '@/lib/format';
import { createClient } from '@/lib/supabase/client';
import {
  CHARGE_CATEGORY_LABELS,
  CHARGE_CATEGORY_OPTIONS,
  type ChargeCategory,
  type LeaseCharge,
} from '@/lib/types';

/**
 * Charges on top of rent.
 *
 * The two kinds are genuinely different things, and the form says so rather than
 * hiding it behind a frequency dropdown:
 *
 *   Every month  — a rule. Stored, and raised automatically with each month's
 *                  rent until it is stopped.
 *   One-off      — a single line on one month's bill. Nothing is stored to
 *                  repeat, because there is nothing to repeat.
 *
 * Only the rules are listed here. A one-off charge is not a rule and has no life
 * of its own — it appears in the tenant's month-by-month ledger above, which is
 * where its money actually is.
 *
 * Handed its charges rather than fetching them: they arrive with the rest of the
 * lease in one call. Writes still happen here, and call onChanged so the lease
 * refetches — a charge moves the balance, not just this list.
 */
export function LeaseChargesPanel({
  leaseId,
  dueDay,
  charges,
  canManage,
  isOwnerAdmin,
  onChanged,
}: {
  leaseId: string;
  dueDay: number;
  charges: LeaseCharge[];
  canManage: boolean;
  isOwnerAdmin: boolean;
  onChanged: () => void;
}) {
  const [error, setError] = useState<string | null>(null);
  const [adding, setAdding] = useState(false);
  const [removing, setRemoving] = useState<string | null>(null);
  const [editing, setEditing] = useState<string | null>(null);
  const [amountDraft, setAmountDraft] = useState('');
  const [saving, setSaving] = useState(false);

  /*
   * Correcting the amount is an UPDATE, which is why both roles can do it:
   * ASSUMPTIONS 2.6c draws the line at deleting, not at correcting. Until now
   * the panel offered no update control at all, so the only way to fix a
   * mistyped figure was Remove-and-re-add — and Remove is owner-only, which left
   * a property manager unable to correct their own typing error at all. Worse,
   * re-adding under the same name is refused by lease_charges_lease_name_uk, so
   * even an owner had to rename the charge, changing the label on every future
   * ledger line. errors.ts already told the user to "edit the existing charge";
   * this is that control.
   *
   * Deliberately amount only. The name is the unique key and appears on every
   * line the rule has already raised; start_month decides what has been billed;
   * changing either rewrites history rather than correcting a figure.
   *
   * Months already raised keep the old amount. raise_new_charge_trg is AFTER
   * INSERT only (20260731000400_charges.sql:246-249), and generate_rent_dues
   * reads the rule fresh each month, so an UPDATE reaches months not yet billed
   * and nothing else. That is the safe half of the failed attempt 2 recorded in
   * ASSUMPTIONS 5.25 — re-pricing months already raised is what put settled
   * tenants back into arrears, and this does not do it.
   */
  async function saveAmount(charge: LeaseCharge) {
    const parsed = parsePositiveMoney(amountDraft);
    if (parsed == null) {
      setError('Enter the corrected amount as a number greater than zero.');
      return;
    }
    if (parsed === Number(charge.amount)) {
      setEditing(null);
      return;
    }

    setError(null);
    setSaving(true);
    const { data: saved, error: updateError } = await createClient()
      .from('lease_charges')
      .update({ amount: parsed })
      .eq('id', charge.id)
      .select('id')
      .maybeSingle();
    setSaving(false);

    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    /*
     * A row the UPDATE policy filters out is zero rows, not an error — so
     * without the select/maybeSingle above and this branch, a refusal would look
     * exactly like a save and the old figure would reappear on the next refetch
     * with nothing said. Same shape as the read-failure rule in ASSUMPTIONS 6.11.
     */
    if (!saved) {
      setError('That charge could not be corrected — it is not on a property you manage.');
      return;
    }
    setEditing(null);
    onChanged();
  }

  async function setActive(charge: LeaseCharge, active: boolean) {
    setError(null);
    const { error: updateError } = await createClient()
      .from('lease_charges')
      .update({ active })
      .eq('id', charge.id);

    if (updateError) {
      setError(friendlyDbError(updateError.message));
      return;
    }
    onChanged();
  }

  // See the note on the same handler in LeaseDepositPanel: the button used to
  // stay live while its own delete was in flight.
  async function remove(charge: LeaseCharge) {
    if (removing) return;

    /*
     * "Stop" and "Remove" sit next to each other and only one of them is
     * recoverable. Stopping leaves the rule on file, so every month it already
     * billed stays explicable and it can be restarted; removing deletes it
     * outright, and the charge lines on past bills lose the thing that explains
     * them. Naming the amount and the charge is what tells the two buttons apart
     * at the moment it matters — and while the charge is still running, saying
     * which one the user probably wanted.
     */
    const confirmed = window.confirm(
      `Remove the ${formatMoney(charge.amount)} ${charge.name} charge, running from ${formatPeriod(charge.start_month)}? This cannot be undone.${
        charge.active ? ' Use Stop instead to end it and keep the record.' : ''
      }`,
    );
    if (!confirmed) return;

    setError(null);
    setRemoving(charge.id);

    const { error: deleteError } = await createClient()
      .from('lease_charges')
      .delete()
      .eq('id', charge.id);

    setRemoving(null);
    if (deleteError) {
      setError(friendlyDbError(deleteError.message));
      return;
    }
    onChanged();
  }

  /*
   * The same window generate_rent_dues and raise_charge_for_month apply, not
   * just `active`.
   *
   * Both gate on start_month <= period_start and end_month >= period_start, so a
   * charge dated to begin in October raises nothing in August — while this
   * header counted it immediately and announced "₹18,000 a month across 1
   * charge, raised with the rent." The form's own note says "from October 2026"
   * two inches above it. The same mismatch overstates the figure for a charge
   * whose end_month has passed but whose `active` flag is still true.
   *
   * thisMonth is built from the Indian calendar day for the same reason the
   * database functions now are: at 02:00 IST on the 1st, a UTC month boundary is
   * still in the previous month.
   */
  const thisMonth = `${new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Kolkata',
    year: 'numeric',
    month: '2-digit',
  })
    .format(new Date())
    .slice(0, 7)}-01`;

  const active = charges.filter(
    (c) =>
      c.active &&
      c.start_month <= thisMonth &&
      (c.end_month == null || c.end_month >= thisMonth),
  );
  const monthlyTotal = active.reduce((sum, c) => sum + Number(c.amount), 0);

  return (
    <Panel
      title="Charges on top of rent"
      description={
        active.length > 0
          ? `${formatMoney(monthlyTotal)} a month across ${active.length} ${
              active.length === 1 ? 'charge' : 'charges'
            }, raised with the rent.`
          : 'CAM, parking and anything else billed alongside rent.'
      }
      padded={false}
      actions={
        canManage && !adding ? (
          <Button variant="secondary" size="sm" onClick={() => setAdding(true)}>
            Add a charge
          </Button>
        ) : undefined
      }
      footer={
        adding ? (
          <AddChargeForm
            leaseId={leaseId}
            dueDay={dueDay}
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

      {charges.length === 0 ? (
        <div className="p-4">
          <EmptyState title="No recurring charges">
            Anything charged every month — CAM, parking, maintenance — can be set up here once and
            then appears on every bill automatically.
          </EmptyState>
        </div>
      ) : (
        <ul className="divide-y divide-line">
          {charges.map((charge) => (
            <li key={charge.id} className="px-4 py-3 md:px-5">
              <div className="flex flex-wrap items-start justify-between gap-x-4 gap-y-2">
                <div className="min-w-0">
                  <p className="flex flex-wrap items-center gap-2 font-semibold text-ink">
                    {charge.name}
                    <Badge tone={charge.active ? 'info' : 'neutral'}>
                      {charge.active ? CHARGE_CATEGORY_LABELS[charge.category] : 'Stopped'}
                    </Badge>
                  </p>
                  <p className="mt-0.5 text-sm text-ink-muted">
                    From {formatPeriod(charge.start_month)}
                    {charge.end_month ? ` to ${formatPeriod(charge.end_month)}` : ' onwards'}
                    {charge.note ? ` · ${charge.note}` : ''}
                  </p>
                </div>
                <div className="flex items-center gap-3">
                  <span className="numeric font-semibold text-ink">
                    {formatMoney(charge.amount)}
                  </span>
                  {canManage ? (
                    <div className="flex items-center gap-2">
                      <Button
                        variant="ghost"
                        size="sm"
                        disabled={editing !== null}
                        onClick={() => {
                          setError(null);
                          setAmountDraft(String(charge.amount));
                          setEditing(charge.id);
                        }}
                      >
                        Correct amount
                      </Button>
                      <Button
                        variant="ghost"
                        size="sm"
                        onClick={() => void setActive(charge, !charge.active)}
                      >
                        {charge.active ? 'Stop' : 'Restart'}
                      </Button>
                      {isOwnerAdmin ? (
                        <Button
                          variant="ghost"
                          size="sm"
                          disabled={removing !== null}
                          onClick={() => void remove(charge)}
                        >
                          Remove
                        </Button>
                      ) : null}
                    </div>
                  ) : null}
                </div>
              </div>

              {editing === charge.id ? (
                <form
                  className="mt-3 border-t border-line pt-3"
                  onSubmit={(event) => {
                    event.preventDefault();
                    void saveAmount(charge);
                  }}
                >
                  <div className="flex flex-wrap items-end gap-3">
                    <Field label={`Corrected amount for ${charge.name}`} htmlFor={`amt-${charge.id}`}>
                      <TextInput
                        id={`amt-${charge.id}`}
                        inputMode="decimal"
                        autoFocus
                        value={amountDraft}
                        onChange={(event) => setAmountDraft(event.target.value)}
                      />
                    </Field>
                    <div className="flex items-center gap-2 pb-1">
                      <Button type="submit" size="sm" disabled={saving}>
                        {saving ? 'Saving…' : 'Save'}
                      </Button>
                      <Button
                        type="button"
                        variant="ghost"
                        size="sm"
                        disabled={saving}
                        onClick={() => {
                          setEditing(null);
                          setError(null);
                        }}
                      >
                        Cancel
                      </Button>
                    </div>
                  </div>
                  <div className="mt-3">
                    <InfoNote>
                      Changing this amount affects future bills only. To correct a bill already
                      raised, give the owner the lease, month and charge name. Existing bills cannot
                      be edited in the app; the owner can arrange a database correction.
                    </InfoNote>
                  </div>
                </form>
              ) : null}
            </li>
          ))}
        </ul>
      )}
    </Panel>
  );
}

function AddChargeForm({
  leaseId,
  dueDay,
  onCancel,
  onSaved,
}: {
  leaseId: string;
  dueDay: number;
  onCancel: () => void;
  onSaved: () => void;
}) {
  const [recurring, setRecurring] = useState(true);
  const [name, setName] = useState('');
  const [category, setCategory] = useState<ChargeCategory>('cam');
  const [amount, setAmount] = useState('');
  const [month, setMonth] = useState(() => todayISO().slice(0, 7));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (busy) return;
    setError(null);

    // See parseMoney: these are text inputs, so "1,500" and "₹1500" both arrive
    // here, and Number() turns both into NaN.
    const value = parsePositiveMoney(amount);
    if (value == null) {
      setError('Enter the amount as a number, for example 1500.');
      return;
    }
    if (name.trim() === '') {
      setError('Give the charge a name, so it can be explained on a bill.');
      return;
    }

    setBusy(true);
    const supabase = createClient();
    const [yearStr, monthStr] = month.split('-');
    const year = Number(yearStr);
    const monthIndex = Number(monthStr);
    const pad = (n: number) => String(n).padStart(2, '0');
    const periodStart = `${year}-${pad(monthIndex)}-01`;

    let saveError;
    if (recurring) {
      ({ error: saveError } = await supabase.from('lease_charges').insert({
        lease_id: leaseId,
        name: name.trim(),
        category,
        amount: value,
        start_month: periodStart,
      }));
    } else {
      // A one-off is a line, not a rule, so it is written straight onto the
      // month. The due date matches that month's rent so both fall due together.
      const lastDay = new Date(year, monthIndex, 0).getDate();
      ({ error: saveError } = await supabase.from('rent_dues').insert({
        lease_id: leaseId,
        period_start: periodStart,
        period_end: `${year}-${pad(monthIndex)}-${pad(lastDay)}`,
        due_date: `${year}-${pad(monthIndex)}-${pad(Math.min(dueDay, lastDay))}`,
        amount: value,
        kind: 'charge',
        label: name.trim(),
      }));
    }

    setBusy(false);
    if (saveError) {
      setError(friendlyDbError(saveError.message));
      return;
    }
    onSaved();
  }

  return (
    <form onSubmit={submit} className="space-y-4">
      <div className="flex flex-wrap items-center gap-2">
        <ToggleChip active={recurring} onClick={() => setRecurring(true)}>
          Every month
        </ToggleChip>
        <ToggleChip active={!recurring} onClick={() => setRecurring(false)}>
          One-off
        </ToggleChip>
      </div>

      <div className="grid grid-cols-1 gap-4 md:grid-cols-2">
        <Field label="What is it for" required>
          <TextInput
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder={recurring ? 'e.g. CAM' : 'e.g. Society transfer fee'}
            required
            autoFocus
          />
        </Field>

        <Field label="Amount" required>
          <TextInput
            inputMode="decimal"
            value={amount}
            onChange={(e) => setAmount(e.target.value)}
            placeholder="e.g. 18000"
            required
          />
        </Field>

        {recurring ? (
          <Field label="Category">
            <Select
              value={category}
              onChange={(e) => setCategory(e.target.value as ChargeCategory)}
            >
              {CHARGE_CATEGORY_OPTIONS.map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </Select>
          </Field>
        ) : null}

        <Field
          label={recurring ? 'Charge from' : 'Which month'}
          hint={
            recurring
              ? 'The first month it applies to.'
              : "Added to that month's bill."
          }
          required
        >
          <TextInput
            type="month"
            value={month}
            onChange={(e) => setMonth(e.target.value)}
            required
          />
        </Field>
      </div>

      {recurring ? (
        <InfoNote>
          This will be added to every month&apos;s rent from {formatPeriod(`${month}-01`)} until you
          stop it. Months already billed keep the amount they were billed at.
        </InfoNote>
      ) : null}

      {error ? <ErrorNote>{error}</ErrorNote> : null}

      <div className="flex gap-2">
        <Button type="submit" size="sm" disabled={busy}>
          {busy ? 'Saving…' : recurring ? 'Add monthly charge' : 'Add to that month'}
        </Button>
        <Button type="button" variant="ghost" size="sm" onClick={onCancel}>
          Cancel
        </Button>
      </div>
    </form>
  );
}
