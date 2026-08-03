-- =============================================================================
-- 20260804000500_integrity.sql
--
-- Six data-integrity defects, all reproduced before being fixed.
-- =============================================================================


-- =============================================================================
-- 1. Moving a meter reading to another agreement stranded its charge.
--
-- sync_electricity_due() cleaned up the old month's electricity line only when
-- period_start changed. lease_id is writable and grantable, so moving a reading
-- from one agreement to another left the first one holding a charge whose
-- reading no longer exists. Reproduced:
--
--     lease1 electricity due after recording    1
--     lease1 STRANDED after moving the reading  1   <- should be 0
--     lease2 electricity due correctly created  1
--     readings actually on lease1 now           0
--
-- The tenant's balance stays permanently inflated by a charge with no reading
-- behind it, and the lease page shows an electricity line with blank meter
-- figures — the one line on that screen that cannot be explained.
--
-- The cleanup now keys on the identity of the row it is replacing, which is the
-- PAIR (lease_id, period_start), not either half of it. There is no third way
-- for that pair to move.
-- =============================================================================
create or replace function public.sync_electricity_due()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_due_date date;
  v_due_day  int;
  v_days     int;
begin
  if tg_op = 'DELETE' then
    delete from public.rent_dues
     where lease_id = old.lease_id
       and period_start = old.period_start
       and kind = 'electricity';
    return old;
  end if;

  -- The electricity line is identified by (lease_id, period_start) — that is
  -- literally the definition of rent_dues_electricity_uk. If EITHER half moves,
  -- the row this reading used to own is a different row now and has to go.
  if tg_op = 'UPDATE'
     and (new.period_start is distinct from old.period_start
          or new.lease_id is distinct from old.lease_id) then
    delete from public.rent_dues
     where lease_id = old.lease_id
       and period_start = old.period_start
       and kind = 'electricity';
  end if;

  select rd.due_date into v_due_date
    from public.rent_dues rd
   where rd.lease_id = new.lease_id
     and rd.period_start = new.period_start
     and rd.kind = 'rent';

  if v_due_date is null then
    select l.due_day into v_due_day from public.leases l where l.id = new.lease_id;
    v_days := extract(
      day from (date_trunc('month', new.period_start) + interval '1 month' - interval '1 day')
    )::int;
    v_due_date := (date_trunc('month', new.period_start)::date
                   + (least(coalesce(v_due_day, 1), v_days) - 1));
  end if;

  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
  values (new.lease_id, new.period_start, new.period_end, v_due_date, new.amount, 'electricity')
  on conflict (lease_id, period_start) where kind = 'electricity' do update
    set amount     = excluded.amount,
        period_end = excluded.period_end,
        due_date   = excluded.due_date;

  return new;
end;
$$;


-- =============================================================================
-- 2. Two units in one property could carry the same label.
--
-- Nothing stopped a second "U-1" in the same building, and property_managers
-- have been able to create units since 20260730000700. Two identical rows in the
-- unit directory and on the monthly collection sheet is how a payment gets
-- logged against the wrong tenancy — there is nothing on screen to tell them
-- apart.
--
-- Comparison is on lower(btrim(label)), because "Shop 4", "shop 4" and "Shop 4 "
-- are the same shop to everyone except a byte comparison.
--
-- Existing duplicates are RENAMED, not rejected. The precedent set by
-- 20260803000100 — refuse and make a human decide — is right when the decision
-- is which tenancy is real. It is wrong here: aborting would strand every
-- migration after this one on a database whose only sin is a typo, and unlike
-- ending a lease, a suffixed label destroys nothing and is visibly wrong on the
-- screen where somebody can correct it in five seconds. The oldest row keeps the
-- name it had.
-- =============================================================================
do $$
declare
  r record;
  v_fixed int := 0;
begin
  for r in
    select u.id, u.label, p.name as property_name,
           row_number() over (partition by u.property_id, lower(btrim(u.label))
                              order by u.created_at, u.id) as n
    from public.units u
    join public.properties p on p.id = u.property_id
  loop
    if r.n > 1 then
      update public.units
         set label = r.label || ' (' || r.n || ')'
       where id = r.id;
      raise notice 'Renamed duplicate unit "%" in % to "% (%)"',
        r.label, r.property_name, r.label, r.n;
      v_fixed := v_fixed + 1;
    end if;
  end loop;

  if v_fixed > 0 then
    raise notice '% duplicate unit label(s) were renamed. Check them on the property screen.', v_fixed;
  end if;
end $$;

create unique index if not exists units_property_label_uk
  on public.units (property_id, lower(btrim(label)));

comment on index public.units_property_label_uk is
  'A unit label is unique within its property, ignoring case and surrounding spaces.';


-- =============================================================================
-- 3. Two staff clearing the same balance at once could both log a 'kept' row.
--
-- resolve_expected_date_on_payment() read the lease, computed the balance and
-- inserted history with no lock. Under READ COMMITTED two part-payments landing
-- in the same instant each see a cleared balance in their own snapshot, and both
-- insert. There was no unique constraint to catch it either.
--
-- Two changes: take the lease's row lock before deciding, so the second
-- transaction re-reads after the first commits and finds expected_payment_date
-- already NULL; and back that with a unique index so the race cannot be won by
-- any path, including the nightly job.
--
-- While here, the trigger stops building the entire balance document to read one
-- number. It called get_lease_balance() — full window function, every period
-- serialised into JSON — and then used a single scalar from it, on AFTER INSERT
-- FOR EACH ROW on payments, the most frequent write in the application. The two
-- sums it actually needs are index-only scans on indexes that already exist.
-- They are exactly equivalent: FIFO allocation exhausts the pool in order, so
-- sum(outstanding) > 0 holds precisely when sum(dues) > sum(payments).
-- =============================================================================

-- Duplicates first, if any exist, keeping the earliest resolution.
delete from public.expected_payment_history a
using public.expected_payment_history b
where a.lease_id = b.lease_id
  and a.expected_date = b.expected_date
  and (a.resolved_at, a.id) > (b.resolved_at, b.id);

create unique index if not exists expected_payment_history_lease_date_uk
  on public.expected_payment_history (lease_id, expected_date);

comment on index public.expected_payment_history_lease_date_uk is
  'One outcome per expected date per agreement. Two staff settling the same balance at once cannot both record a kept.';

create or replace function public.resolve_expected_date_on_payment()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_lease       record;
  v_outstanding numeric(14, 2);
begin
  -- FOR UPDATE, so a second payment settling the same balance waits here and
  -- then re-reads: it will find expected_payment_date already cleared and stop.
  select l.id, l.tenant_id, l.expected_payment_date
    into v_lease
  from public.leases l
  where l.id = new.lease_id
  for update;

  if not found or v_lease.expected_payment_date is null then
    return null;
  end if;

  select coalesce((select sum(rd.amount) from public.rent_dues rd where rd.lease_id = v_lease.id), 0)
       - coalesce((select sum(pm.amount) from public.payments pm where pm.lease_id = v_lease.id), 0)
    into v_outstanding;

  -- Still money owed: the expected date stands, nothing to resolve yet.
  if v_outstanding > 0 then
    return null;
  end if;

  insert into public.expected_payment_history
    (lease_id, tenant_id, expected_date, balance_at_time, outcome, resolved_at)
  values
    (v_lease.id, v_lease.tenant_id, v_lease.expected_payment_date, 0, 'kept', now())
  on conflict (lease_id, expected_date) do nothing;

  update public.leases
     set expected_payment_date = null
   where id = v_lease.id;

  return null;
end;
$$;


-- =============================================================================
-- 4. A one-off charge dated mid-month vanished from the sheet it was on.
--
-- get_property_month_sheet() and the statement both bucket by
-- period_start = date_trunc('month', ...). rent_dues_insert lets an owner_admin
-- choose any period_start, so a charge dated the 15th counted towards what the
-- tenant owes while appearing nowhere in the month's itemisation. Reproduced:
--
--     balance total_due           12500.00
--     month sheet, other charges      0.00   <- the 2500 charge is invisible
--
-- "The sheet doesn't add up to what he owes", with nothing on the sheet to
-- explain the gap. The application always sends the 1st, so this is reachable
-- through the API rather than the UI — which is exactly the kind of thing a
-- constraint is for.
--
-- Scoped to kind = 'charge' on purpose. Rent and electricity periods are
-- month-aligned by construction (generation date_truncs, and a reading is
-- recorded against a month picker), so a blanket constraint would be asserting
-- something about historical rows this migration cannot see, on a production
-- database, with the whole remaining migration chain behind it.
--
-- And a charge line needs a name. It is the only kind whose label is the entire
-- explanation of why money is owed; "Charge — ₹2,500" with no name on a
-- statement is not a bill anybody can act on.
-- =============================================================================
alter table public.rent_dues
  drop constraint if exists rent_dues_charge_month_chk;
alter table public.rent_dues
  add constraint rent_dues_charge_month_chk
  check (kind <> 'charge' or period_start = date_trunc('month', period_start)::date);

alter table public.rent_dues
  drop constraint if exists rent_dues_charge_label_chk;
alter table public.rent_dues
  add constraint rent_dues_charge_label_chk
  check (kind <> 'charge' or (label is not null and btrim(label) <> ''));


-- =============================================================================
-- 5. "Not in the future" was judged in the wrong timezone.
--
-- payments_paid_date_not_future and deposit_entries_not_future_chk compared
-- against current_date, which is the DATABASE's date. 20260730000050 tries to
-- pin that to Asia/Kolkata, but does it inside an exception handler that
-- swallows insufficient_privilege, and the setting only reaches NEW connections
-- — which Supabase's pooler holds open. So on a UTC database, between midnight
-- and 05:30 IST, a receipt dated today is "in the future" and refused.
--
-- Someone doing the day's books at 11pm gets told the date they just typed is
-- impossible. Neither constraint name was mapped in friendlyDbError either, so
-- what they actually saw was raw Postgres text.
--
-- The comparison is now explicit about which calendar it means, and no longer
-- depends on a setting that may not have applied.
-- =============================================================================
alter table public.payments drop constraint if exists payments_paid_date_not_future;
alter table public.payments
  add constraint payments_paid_date_not_future
  check (paid_date <= (now() at time zone 'Asia/Kolkata')::date);

alter table public.deposit_entries drop constraint if exists deposit_entries_not_future_chk;
alter table public.deposit_entries
  add constraint deposit_entries_not_future_chk
  check (occurred_on <= (now() at time zone 'Asia/Kolkata')::date);


-- =============================================================================
-- 6. renew_lease(…, null, …) failed with a not-null violation.
--
-- p_start_date has no default and no guard. The transaction rolls back so
-- nothing is damaged, but the user is shown raw Postgres text about a column
-- they have never heard of. Every other refusal in this function names what is
-- wrong in a sentence; this one just needed to as well.
-- =============================================================================
create or replace function public.renew_lease(
  p_lease_id     uuid,
  p_start_date   date,
  p_end_date     date    default null,
  p_rent_amount  numeric default null,
  p_due_day      int     default null,
  p_copy_charges boolean default true,
  p_copy_parties boolean default true
)
returns uuid
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  old_lease public.leases%rowtype;
  v_new_id  uuid;
  v_month   date := date_trunc('month', p_start_date)::date;
  v_closed  date := p_start_date - 1;
  v_early   boolean;
begin
  -- p_start_date has no default and had no guard: renewing with the date left
  -- blank produced a raw not-null violation naming a column the user has never
  -- heard of. The transaction always rolled back, so nothing was ever damaged —
  -- this is only about saying which box is empty. Every other refusal in this
  -- function already does.
  if p_start_date is null then
    raise exception 'Choose the date the renewed agreement starts'
      using errcode = '22004';
  end if;

  -- RLS-filtered: an invisible lease behaves exactly like a missing one.
  select * into old_lease from public.leases where id = p_lease_id;
  if not found then
    raise exception 'That agreement does not exist, or is not one of yours'
      using errcode = '42501';
  end if;

  if old_lease.renewal_status = 'renewed' then
    raise exception 'This agreement has already been renewed'
      using errcode = '23505';
  end if;

  v_early := old_lease.end_date is not null and v_closed < old_lease.end_date;

  update public.leases
     set status         = 'ended',
         renewal_status = 'renewed',
         renewal_date   = p_start_date,
         -- The old agreement stops the day before the new one starts, unless it
         -- had already agreed to finish earlier than that.
         end_date       = least(end_date, v_closed),
         termination_reason = case
           when not v_early then termination_reason
           else trim(
             coalesce(termination_reason || ' ', '') ||
             format(
               'Ended early on %s because a replacement agreement starts %s. The agreed term ran to %s.',
               to_char(v_closed, 'DD Mon YYYY'),
               to_char(p_start_date, 'DD Mon YYYY'),
               to_char(old_lease.end_date, 'DD Mon YYYY')
             )
           )
         end
   where id = old_lease.id
     -- Re-checked after the row lock is granted, which is what makes two
     -- simultaneous renewals mutually exclusive rather than merely unlikely.
     and renewal_status is distinct from 'renewed';

  if not found then
    raise exception 'This agreement has already been renewed'
      using errcode = '23505';
  end if;

  insert into public.leases (
    unit_id, tenant_id, rent_amount, due_day, escalation_terms, deposit,
    electricity_rate, status, start_date, end_date, possession_date, handover_date,
    notice_period_days, lock_in_months, registration_status, stamp_duty_paid_by,
    utilities_paid_by, parking_slots, renewed_from_lease_id, renewal_status
  )
  values (
    old_lease.unit_id, old_lease.tenant_id,
    coalesce(p_rent_amount, old_lease.rent_amount),
    coalesce(p_due_day, old_lease.due_day),
    old_lease.escalation_terms, old_lease.deposit,
    old_lease.electricity_rate, 'active', p_start_date, p_end_date,
    old_lease.possession_date, old_lease.handover_date,
    old_lease.notice_period_days, old_lease.lock_in_months,
    -- A renewal is a fresh agreement, so its registration starts over rather
    -- than inheriting the old one's number and date.
    case when old_lease.registration_status = 'not_required'
         then 'not_required'::registration_status
         else 'pending'::registration_status end,
    old_lease.stamp_duty_paid_by, old_lease.utilities_paid_by,
    old_lease.parking_slots, old_lease.id, 'not_started'
  )
  returning id into v_new_id;

  if p_copy_charges then
    insert into public.lease_charges
      (lease_id, name, category, amount, start_month, end_month, active, note, created_by)
    select v_new_id, lc.name, lc.category, lc.amount, v_month, null, true, lc.note, auth.uid()
    from public.lease_charges lc
    where lc.lease_id = old_lease.id and lc.active;
  end if;

  if p_copy_parties then
    insert into public.lease_parties
      (lease_id, role, name, phone, email, id_proof_type, id_proof_number, note, created_by)
    select v_new_id, lp.role, lp.name, lp.phone, lp.email,
           lp.id_proof_type, lp.id_proof_number, lp.note, auth.uid()
    from public.lease_parties lp
    where lp.lease_id = old_lease.id;
  end if;

  return v_new_id;
end;
$$;

comment on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) is
  'Ends an agreement and opens its successor on the same unit, in one transaction. The old one is closed first because leases_one_active_per_unit cannot be deferred.';
