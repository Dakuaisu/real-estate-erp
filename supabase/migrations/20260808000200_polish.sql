-- =============================================================================
-- 20260808000200_polish.sql
--
-- Findings from the final polish audit that live in the database.
--
--   1. resolve_expected_payment_dates() could break permanently. Its insert into
--      expected_payment_history had no ON CONFLICT, though the trigger that
--      writes the identical row has had one since 20260804000500 and the unique
--      index came from that same migration. One repeated expected date aborts
--      the whole nightly loop, leaves the offending date uncleared, and so fails
--      again every night after, silently. This is the one finding in that audit
--      that could not be recovered from without somebody noticing first.
--
--   2. payments and deposit_entries have no duplicate protection of any kind.
--      The only guard is a disabled button in the browser, which does not cover
--      the case this application actually meets: a request that times out on a
--      mobile connection after the server has already committed, and is retried.
--      A duplicated payment quietly reduces what a tenant owes and drops them
--      off the follow-up list; a duplicated deposit receipt doubles what the
--      business believes it has to give back.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The nightly job survives a repeated expected date.
-- -----------------------------------------------------------------------------
create or replace function public.resolve_expected_payment_dates(p_as_of date default current_date)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_outstanding numeric(14, 2);
  v_resolved    int := 0;
  r             record;
begin
  -- Authorization here is the GRANT, not an if-statement (see the note in
  -- 20260730000300_functions.sql); this check is defence in depth. It applies to
  -- people with sessions, which is what request_is_end_user() means — pg_cron,
  -- the SQL editor and the service key are all outside it.
  if public.request_is_end_user() and not public.is_owner_admin() then
    raise exception 'resolve_expected_payment_dates: not authorized' using errcode = '42501';
  end if;

  for r in
    select l.id, l.tenant_id, l.expected_payment_date
    from public.leases l
    where l.expected_payment_date is not null
      and l.expected_payment_date < p_as_of
  loop
    -- Two index-only sums, not a whole balance document.
    --
    -- get_lease_balance() walks the lease's entire rent history with a window
    -- function, allocates every payment against every period, and builds a JSON
    -- array of the lot — all of which is discarded here except this one number.
    -- The sibling trigger resolve_expected_date_on_payment() has always done it
    -- this way; 20260804000500 argues why the two agree, and both sums are
    -- index-only scans on rent_dues_lease_amount_idx and payments_lease_amount_idx.
    --
    -- Measured on the bench portfolio, 300 leases with a lapsed date:
    -- 404 ms before, 79 ms after.
    --
    -- greatest(..., 0) is not decoration. total_outstanding is a sum of per-period
    -- outstanding amounts, each of them clamped at zero by the FIFO allocation,
    -- so an OVERPAID lease reports 0 and not a negative number — and this figure
    -- is written to expected_payment_history.balance_at_time, which is
    -- append-only. Without the clamp every overpaid tenancy would record a
    -- negative balance where it used to record zero. The outcome is unaffected
    -- either way (both are <= 0, both are 'kept'), which is exactly what makes
    -- it the kind of difference that would have shipped unnoticed.
    select greatest(
             coalesce((select sum(rd.amount) from public.rent_dues rd
                        where rd.lease_id = r.id), 0)
           - coalesce((select sum(pm.amount) from public.payments pm
                        where pm.lease_id = r.id), 0),
             0)
      into v_outstanding;

    -- The same guard the trigger has had since 20260804000500, and the reason
    -- this migration exists.
    --
    -- expected_payment_history_lease_date_uk is unique on (lease_id,
    -- expected_date), and the duplicate is reachable through ordinary use: a
    -- tenant promises the 20th and pays in full, so the trigger writes 'kept'
    -- and clears the date; a new charge is raised; the manager sets the 20th
    -- again, which is still a future date so nothing on the form objects. The
    -- night after, this insert raises 23505.
    --
    -- A plpgsql function is one transaction, so that single conflict aborted
    -- and rolled back the WHOLE loop — every lease that night, not just the
    -- one — and because the update below never ran, the offending date was
    -- never cleared, so it failed identically every night after. Nothing
    -- reports it: rent_generation_health() watches rent generation, not this
    -- job, and no user is present at 00:30 to see the error friendlyDbError
    -- already knows how to phrase.
    insert into public.expected_payment_history
      (lease_id, tenant_id, expected_date, balance_at_time, outcome, resolved_at)
    values
      (r.id, r.tenant_id, r.expected_payment_date, v_outstanding,
       (case when v_outstanding <= 0 then 'kept' else 'missed' end)::expected_payment_outcome,
       now())
    on conflict (lease_id, expected_date) do nothing;

    -- Outside the insert's success, deliberately. Clearing the date is the
    -- point of this job; if the history row was already there, the work is
    -- done and leaving the date set would bring the same lease back tomorrow
    -- and every night after.
    update public.leases
       set expected_payment_date = null
     where id = r.id;

    v_resolved := v_resolved + 1;
  end loop;

  return v_resolved;
end;
$$;


-- -----------------------------------------------------------------------------
-- 2. Same lease, same day, same amount, same mode — almost certainly twice.
--
-- Deliberately not a strict "one payment per lease per day": a tenant paying two
-- identical instalments on one day is unusual but real, and a constraint that
-- forbade it would push somebody into falsifying a date or an amount to get the
-- record in. Every column of the tuple has to match before this fires, and when
-- it does the message tells them how to record it honestly.
--
-- Not an idempotency key, which would be the strictly correct answer. That is a
-- schema change plus a client change, and the only case it catches which this
-- does not is two genuinely identical payments arriving through different
-- retries — where this index gives the right answer anyway.
--
-- Deposits get the same treatment for the same reason. `kind` is included
-- because a receipt and a deduction of the same amount on the same day is a
-- correction, not a duplicate.
-- -----------------------------------------------------------------------------
do $$
declare
  v_dupes int;
begin
  select count(*) into v_dupes from (
    select 1 from public.payments
    group by lease_id, paid_date, amount, mode having count(*) > 1
  ) d;
  if v_dupes > 0 then
    raise exception
      'Cannot add payments_no_same_day_duplicate: % group(s) of identical same-day payments already exist. Reconcile them first — this is itself the finding.',
      v_dupes;
  end if;
end $$;

create unique index if not exists payments_no_same_day_duplicate
  on public.payments (lease_id, paid_date, amount, mode);

comment on index public.payments_no_same_day_duplicate is
  'Catches an accidental duplicate payment — same lease, same day, same amount, same mode — which the client-side busy flag cannot, because it does not survive a timed-out request being retried.';

do $$
declare
  v_dupes int;
begin
  select count(*) into v_dupes from (
    select 1 from public.deposit_entries
    group by lease_id, occurred_on, kind, amount having count(*) > 1
  ) d;
  if v_dupes > 0 then
    raise exception
      'Cannot add deposit_entries_no_same_day_duplicate: % group(s) of identical same-day deposit movements already exist. Reconcile them first.',
      v_dupes;
  end if;
end $$;

create unique index if not exists deposit_entries_no_same_day_duplicate
  on public.deposit_entries (lease_id, occurred_on, kind, amount);

comment on index public.deposit_entries_no_same_day_duplicate is
  'Same reasoning as payments_no_same_day_duplicate. A duplicated receipt overstates what the business owes the tenant back.';
