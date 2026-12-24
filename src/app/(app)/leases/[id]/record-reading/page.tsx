'use client';

import { useParams, useRouter } from 'next/navigation';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { useMemo, useState } from 'react';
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
  TextInput,
  Textarea,
} from '@/components/ui';
import { friendlyDbError } from '@/lib/errors';
import { formatMoney, formatPeriod, parseMoney, todayISO, unitsBetween } from '@/lib/format';
import { keys } from '@/lib/query';
import { createClient } from '@/lib/supabase/client';
import type { ElectricityReading } from '@/lib/types';

type LeaseForReading = {
  id: string;
  due_day: number;
  electricity_rate: number | null;
  tenants: { name: string } | null;
  units: { label: string; properties: { name: string } | null } | null;
};

/**
 * What somebody has typed, and the month they typed it for. The month travels
 * with the values because the fields mean nothing without it: switching month
 * makes these entries belong to a different month, and the form falls back to
 * what is on file for the new one.
 */
type Typed = {
  month: string;
  opening?: string;
  closing?: string;
  rate?: string;
  note?: string;
};

/**
 * How far above the previous month's usage a figure has to be before the form
 * asks about it. Loose on purpose — see the note at the point of use.
 */
const SPIKE_MULTIPLE = 3;

/**
 * Record a month's meter readings (opening and closing) for a lease.
 *
 * The charge is never typed. Staff enter what the meter said at the start and
 * end of the month plus the rate; the database derives units and amount from
 * those, and raises the charge against the tenant automatically. The running
 * total shown here is a preview of that same arithmetic, so what the user sees
 * before saving is what gets stored.
 *
 * The opening reading pre-fills from last month's closing reading, because on a
 * continuous meter they are the same number and re-typing it is how gaps and
 * transposition errors get in.
 */
export default function RecordReadingPage() {
  const params = useParams<{ id: string }>();
  const router = useRouter();
  const leaseId = params.id;
  const queryClient = useQueryClient();

  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Default to last month: a meter is read after the month it measures.
  const [month, setMonth] = useState(() => {
    const now = new Date();
    const previous = new Date(now.getFullYear(), now.getMonth() - 1, 1);
    return `${previous.getFullYear()}-${String(previous.getMonth() + 1).padStart(2, '0')}`;
  });
  const [typed, setTyped] = useState<Typed | null>(null);

  /*
   * The lease and the ledger stay two queries rather than one Promise.all,
   * because their failures mean different things — a lease that will not load
   * closes the page, a ledger that will not load closes the form (see below) —
   * and one result could only carry one of them. Both hang off keys.lease(id),
   * so saving a reading refetches them instead of leaving last month's figures
   * in the fields; their own sub-keys because neither column list is the one
   * get_lease_page returns.
   */
  const {
    data: lease,
    error: loadError,
    isPending: leasePending,
    refetch: reloadLease,
  } = useQuery({
    queryKey: [...keys.lease(leaseId), 'reading-context'],
    queryFn: async (): Promise<LeaseForReading> => {
      const { data, error: readError } = await createClient()
        .from('leases')
        .select('id, due_day, electricity_rate, tenants(name), units(label, properties(name))')
        .eq('id', leaseId)
        .maybeSingle();

      // A read that failed is not a lease that does not exist — the sentinel
      // keeps them apart. See the note in log-payment/page.tsx.
      if (readError) throw new Error(friendlyDbError(readError.message));
      if (!data) throw new Error('missing');
      return data as LeaseForReading;
    },
  });
  const missing = loadError?.message === 'missing';

  /*
   * An empty ledger and a ledger that would not load look identical to
   * everything below this line, and they mean opposite things. With no
   * readings the form offers a fresh month with no opening figure and submits
   * an INSERT; if a reading for that month actually exists, the unique
   * constraint refuses it and the person is told they have a duplicate when
   * what really happened is that the page could not read.
   *
   * Worse is the near miss: the opening reading is normally carried over from
   * the previous month, and with the ledger unread there is nothing to carry,
   * so a plausible number typed by hand goes in unchallenged and the units for
   * the month are wrong.
   *
   * So the ledger is either known or the form is closed.
   */
  const {
    data: readings,
    isPending: readingsPending,
    isError: readingsFailed,
    refetch: reloadReadings,
  } = useQuery({
    queryKey: [...keys.lease(leaseId), 'reading-ledger'],
    queryFn: async (): Promise<ElectricityReading[]> => {
      const { data, error: readError } = await createClient()
        .from('electricity_readings')
        .select('id, lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit, units_consumed, amount, note, recorded_by, recorded_at')
        .eq('lease_id', leaseId)
        .order('period_start', { ascending: false });

      // The note under the form says what a failure here means and what to do
      // about it, so the raw message would only be a second red box saying
      // less.
      if (readError) throw new Error(friendlyDbError(readError.message));
      return (data ?? []) as ElectricityReading[];
    },
  });

  // The reading immediately before the month being entered, whichever month that is.
  const previous = useMemo(() => {
    const start = `${month}-01`;
    return readings?.find((r) => r.period_start < start) ?? null;
  }, [readings, month]);

  const existing = useMemo(
    () => readings?.find((r) => r.period_start === `${month}-01`) ?? null,
    [readings, month],
  );

  /**
   * What the form shows: what somebody typed for the month on screen, and
   * otherwise what is on file for it.
   *
   * Correcting a month already on file has to start from what is on file —
   * otherwise "Update reading" presents empty fields and the whole thing has to
   * be retyped from the meter book. A fresh month starts from the previous
   * month's closing reading, which on a continuous meter is the same number, and
   * from the lease's own rate.
   *
   * Derived rather than copied into state by an effect: the ledger can now
   * refetch under this form, and a seed written once per month would hold the
   * fields at figures the database no longer agrees with.
   */
  const onFile = existing
    ? {
        opening: String(existing.opening_reading),
        closing: String(existing.closing_reading),
        rate: String(existing.rate_per_unit),
        note: existing.note ?? '',
      }
    : {
        opening: previous ? String(previous.closing_reading) : '',
        closing: '',
        rate: lease?.electricity_rate != null ? String(lease.electricity_rate) : '',
        note: '',
      };

  const entered = typed?.month === month ? typed : null;
  const opening = entered?.opening ?? onFile.opening;
  const closing = entered?.closing ?? onFile.closing;
  const rate = entered?.rate ?? onFile.rate;
  const note = entered?.note ?? onFile.note;

  // Typing into a field for a different month than the one the entries belong
  // to starts them again, which is what switching month has always done.
  const enter = (field: Exclude<keyof Typed, 'month'>, value: string) =>
    setTyped((t) => (t?.month === month ? { ...t, [field]: value } : { month, [field]: value }));

  /*
   * parseMoney, not Number, on all three — the last bare Number() left on a
   * free-text field in the app.
   *
   * The hint under "Price per unit" renders the stored rate through formatMoney
   * and so reads "This lease is set to ₹13." Type that back, exactly as shown,
   * and Number('₹13') is NaN. It reached the payload as null, the NOT NULL
   * column refused it, and errors.ts mapped the refusal to "Something needed was
   * left blank" — on a form with three visibly filled fields.
   *
   * Every guard downstream failed the same way, because NaN makes comparisons
   * false rather than true: `Number(closing) < Number(opening)` did not fire,
   * and the preview printed "180 units used at ₹0 each · ₹0" because formatMoney
   * renders a non-finite number as ₹0. The user was shown a zero bill and then
   * told a field was blank.
   *
   * format.ts:206 already argues this case in full for every other money field
   * in the app: people here type ₹ and lakh commas, and Number() does not read
   * either.
   */
  const openingNum = parseMoney(opening);
  const closingNum = parseMoney(closing);
  const rateNum = parseMoney(rate);

  const units =
    openingNum != null && closingNum != null && closingNum >= openingNum
      ? unitsBetween(openingNum, closingNum)
      : null;
  const amount = units != null && rateNum != null ? units * rateNum : null;

  /*
   * A soft check on the size of the jump.
   *
   * The hard check below only catches a closing reading BELOW the opening one.
   * The transposition the other way — 4390 typed as 43900 — passes everything:
   * it is higher than the opening, the arithmetic on it is correct, and the
   * database bills 39,890 units at the going rate without complaint. Nothing
   * downstream can tell it from a real month, and the tenant is the one who
   * finds out.
   *
   * Flagged, never blocked. A unit that stood empty and is now lived in really
   * does multiply its usage several times over, and a form that refuses to
   * record a true reading is worse than one that asks about it.
   *
   * Only against a month that exists and actually used something: three times
   * zero is zero, so an empty previous month would flag every figure entered
   * after it.
   */
  const spiked =
    units != null &&
    previous != null &&
    previous.units_consumed > 0 &&
    units > previous.units_consumed * SPIKE_MULTIPLE;

  async function submit(event: React.FormEvent) {
    event.preventDefault();
    if (busy) return;

    /*
     * setBusy FIRST, before the round trip to getUser().
     *
     * "Save reading" is disabled on `busy`, and busy was set after that request
     * — so on a field connection the button stayed live for the whole of it,
     * long enough for a second tap to start a second submit.
     *
     * The (lease_id, period_start) unique index stops the second INSERT becoming
     * a second reading, so what the user gets is not a duplicate but a raw
     * constraint failure for a save that in fact worked. The correction path has
     * no such index behind it: two UPDATEs simply both run.
     */
    setBusy(true);
    setError(null);

    /*
     * Unreadable figures are refused BEFORE the ordering test, because a NaN
     * makes that test false and slips past it. Each is named separately so the
     * message points at the box to fix rather than at the form.
     */
    if (openingNum == null || closingNum == null) {
      setBusy(false);
      setError('Enter both meter readings as plain numbers, for example 4200.');
      return;
    }
    if (rateNum == null || rateNum <= 0) {
      setBusy(false);
      setError('Enter the price per unit as a number greater than zero, for example 13.');
      return;
    }

    if (closingNum < openingNum) {
      setBusy(false);
      setError('The closing reading cannot be lower than the opening reading. Please check both.');
      return;
    }

    const [yearStr, monthStr] = month.split('-');
    const year = Number(yearStr);
    const monthIndex = Number(monthStr);
    const lastDay = new Date(year, monthIndex, 0).getDate();
    const pad = (n: number) => String(n).padStart(2, '0');

    const { data: session } = await createClient().auth.getUser();
    const userId = session.user?.id;
    if (!userId) {
      setBusy(false);
      setError('Your session has expired. Please sign in again.');
      return;
    }

    const supabase = createClient();
    const payload = {
      lease_id: leaseId,
      period_start: `${year}-${pad(monthIndex)}-01`,
      period_end: `${year}-${pad(monthIndex)}-${pad(lastDay)}`,
      opening_reading: openingNum,
      closing_reading: closingNum,
      rate_per_unit: rateNum,
      note: note.trim() || null,
      recorded_by: userId,
    };

    // Correcting a month already on file is an update, not a second reading —
    // one reading per lease per month is a database constraint, so inserting
    // would simply fail.
    /*
     * recorded_by is dropped on the UPDATE path. Correcting a figure does not
     * make you the person who took the reading, and electricity_readings_update
     * does not ask for it — sending it simply overwrote whoever originally
     * recorded the month, which is audit information the correction had no
     * reason to destroy.
     */
    const correction = { ...payload };
    delete (correction as { recorded_by?: string }).recorded_by;

    const { error: saveError } = existing
      ? await supabase.from('electricity_readings').update(correction).eq('id', existing.id)
      : await supabase.from('electricity_readings').insert(payload);

    setBusy(false);
    if (saveError) {
      setError(friendlyDbError(saveError.message));
      return;
    }
    void queryClient.invalidateQueries({ queryKey: keys.lease(leaseId) });
    void queryClient.invalidateQueries({ queryKey: keys.followUp });
    void queryClient.invalidateQueries({ queryKey: keys.tenants });
    // A meter reading is billed to the tenant, so it moves the per-unit "Owed"
    // figure on the property page exactly as a rent period does.
    void queryClient.invalidateQueries({ queryKey: keys.properties });
    router.push(`/leases/${leaseId}`);
  }

  const header = (
    <PageHeader
      title="Record meter reading"
      subtitle={
        lease ? `${lease.tenants?.name ?? 'Tenant'} · ${lease.units?.label ?? ''}` : undefined
      }
      breadcrumbs={[{ label: 'Lease', href: `/leases/${leaseId}` }, { label: 'Meter reading' }]}
      backHref={`/leases/${leaseId}`}
    />
  );

  // Both reads, as before: the form cannot be drawn from the lease alone, and
  // filling the opening figure in a second later would have somebody typing
  // over a number that was about to arrive.
  if (leasePending || readingsPending) {
    return (
      <div className="max-w-3xl">
        {header}
        <SkeletonForm fields={4} label="Loading lease" />
      </div>
    );
  }

  /*
   * Only when there is nothing to show. This screen refetches on window focus,
   * and a field worker who tabs away on a bad connection and comes back must not
   * find the form they were filling in replaced by an error page. TanStack keeps
   * the last good data through a failed refetch, so having data is exactly the
   * condition for staying put.
   */
  if (loadError && !missing && !lease) {
    return (
      <div className="max-w-3xl">
        {header}
        <ErrorState
          title="Could not load this lease"
          action={
            // The page-level retry reloads both, as it always has: whatever
            // knocked the lease read over most likely took the ledger with it.
            <Button
              onClick={() => {
                void reloadLease();
                void reloadReadings();
              }}
            >
              Try again
            </Button>
          }
        >
          {loadError.message}
        </ErrorState>
      </div>
    );
  }

  if (missing || !lease) {
    return (
      <div className="max-w-3xl">
        {header}
        <EmptyState title="Not available">
          This lease either does not exist or is not one of yours.
        </EmptyState>
      </div>
    );
  }

  return (
    <div className="max-w-3xl">
      {header}

      <Panel>
        <form onSubmit={submit} className="space-y-6">
          <Fieldset legend="Which month" columns={1}>
            <Field
              label="Month the reading covers"
              hint="The charge is added to this month's rent."
              required
            >
              <TextInput
                type="month"
                value={month}
                max={todayISO().slice(0, 7)}
                onChange={(e) => setMonth(e.target.value)}
                required
              />
            </Field>
          </Fieldset>

          {existing ? (
            <InfoNote>
              {formatPeriod(`${month}-01`)} already has a reading on file, charged at{' '}
              {formatMoney(existing.amount)}. Saving will correct it, and the tenant&apos;s balance
              will be adjusted to match.
            </InfoNote>
          ) : null}

          <Fieldset legend="Meter readings" columns={2}>
            <Field
              label="Reading at the start of the month"
              hint={
                !existing && previous
                  ? `Filled in from ${formatPeriod(previous.period_start)}'s closing reading.`
                  : undefined
              }
              required
            >
              <TextInput
                inputMode="decimal"
                value={opening}
                onChange={(e) => enter('opening', e.target.value)}
                placeholder="e.g. 4210"
                required
              />
            </Field>

            <Field label="Reading at the end of the month" required>
              <TextInput
                inputMode="decimal"
                value={closing}
                onChange={(e) => enter('closing', e.target.value)}
                placeholder="e.g. 4390"
                required
              />
            </Field>

            <Field
              label="Price per unit"
              hint={
                lease.electricity_rate != null
                  ? `This lease is set to ${formatMoney(lease.electricity_rate)}. Change it here for this month only.`
                  : 'No rate is saved on this lease yet.'
              }
              required
            >
              <TextInput
                inputMode="decimal"
                value={rate}
                onChange={(e) => enter('rate', e.target.value)}
                placeholder="e.g. 13"
                required
              />
            </Field>

            <Field label="Note" hint="Optional — e.g. meter replaced.">
              <Textarea rows={2} value={note} onChange={(e) => enter('note', e.target.value)} />
            </Field>
          </Fieldset>

          {/* The same arithmetic the database will apply, shown before saving. */}
          <div className="rounded-panel border border-line bg-sunken px-4 py-3.5">
            {units == null || amount == null ? (
              <p className="text-sm text-ink-muted">
                Enter both readings and the price per unit to see the amount.
              </p>
            ) : (
              <>
                <div className="flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1">
                  <p className="text-sm text-ink-muted">
                    <span className="numeric font-medium text-ink">{units}</span> units used at{' '}
                    <span className="numeric font-medium text-ink">{formatMoney(rateNum ?? 0)}</span>{' '}
                    each
                  </p>
                  <p className="numeric text-xl font-semibold text-ink">{formatMoney(amount)}</p>
                </div>

                {/*
                  Inside the preview rather than beside the field, because what
                  is worth checking is the bill this produces, not the digits on
                  their own — and it is amber rather than red because the figure
                  may well be right. Saving is not blocked; see `spiked`.
                */}
                {spiked && previous ? (
                  <p className="mt-3 border-t border-warning-line pt-3 text-sm text-warning">
                    That is well above {formatPeriod(previous.period_start)}, which used{' '}
                    <span className="numeric font-medium">{previous.units_consumed}</span> units.
                    Check the closing reading for an extra digit — saved as it stands, this is what
                    the tenant will be charged.
                  </p>
                ) : null}
              </>
            )}
          </div>

          {/*
            The live warning, on the parsed values. Bare Number() meant this
            never fired on a comma-formatted reading — NaN < NaN is false — so
            the one hint that catches a transposed pair stayed silent on exactly
            the input people type.
          */}
          {closingNum != null && openingNum != null && closingNum < openingNum ? (
            <ErrorNote>
              The closing reading is lower than the opening reading. If the meter was replaced,
              record the change in the note and enter the readings from the new meter.
            </ErrorNote>
          ) : null}

          {error ? <ErrorNote>{error}</ErrorNote> : null}

          {readingsFailed ? (
            <ErrorNote>
              The readings already on file could not be loaded, so this form cannot tell whether
              this month has been recorded or what last month&apos;s closing figure was. Try again
              before entering anything.
            </ErrorNote>
          ) : null}

          <FormActions>
            <Button type="button" variant="ghost" onClick={() => router.back()}>
              Cancel
            </Button>
            {readingsFailed ? (
              // Only the ledger is retried — the lease itself loaded, or this
              // form would not be on screen.
              <Button
                type="button"
                variant="secondary"
                disabled={busy}
                onClick={() => void reloadReadings()}
              >
                Try again
              </Button>
            ) : null}
            {/*
              Also gated on `units == null`: the preview above says "Enter both
              readings and the price per unit" in exactly that state, and Save
              stayed live underneath it, so the form invited a save it had
              already said it could not compute.
            */}
            <Button type="submit" disabled={busy || readingsFailed || units == null}>
              {busy ? 'Saving…' : existing ? 'Update reading' : 'Save reading'}
            </Button>
          </FormActions>
        </form>
      </Panel>
    </div>
  );
}
