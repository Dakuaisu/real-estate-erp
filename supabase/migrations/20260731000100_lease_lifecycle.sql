-- =============================================================================
-- 20260731000100_lease_lifecycle.sql
--
-- The lease grows from "rent, due day, deposit" into a record that can carry a
-- real tenancy: a term with dates, a notice and lock-in, a registration, an
-- ending, and a link to whatever replaced it.
--
-- Two things here change existing behaviour rather than just adding fields, and
-- both are called out where they happen:
--   * rent-due generation becomes bounded by the lease term (see the bottom of
--     this file). Until now every active lease generated a period every month,
--     for ever, because there was nothing to say when the tenancy began or ended.
--   * a renewal creates a NEW lease row linked to the old one. Rent periods and
--     payments stay attached to the agreement they arose under, so neither
--     agreement's history is rewritten by the other.
-- =============================================================================

do $$ begin
  create type renewal_status as enum
    ('not_started', 'in_discussion', 'renewed', 'not_renewing', 'terminated');
exception when duplicate_object then null; end $$;

do $$ begin
  create type registration_status as enum ('not_required', 'pending', 'registered');
exception when duplicate_object then null; end $$;

-- Who carries a cost. Used for stamp duty, brokerage and utilities.
do $$ begin
  create type paid_by as enum ('landlord', 'tenant', 'shared');
exception when duplicate_object then null; end $$;

-- What a unit is doing, for the states a person sets by hand. Occupancy is NOT
-- in here — see get_unit_directory() in 20260731000500.
do $$ begin
  create type unit_availability as enum
    ('available', 'under_maintenance', 'blocked', 'reserved', 'unavailable');
exception when duplicate_object then null; end $$;


-- -----------------------------------------------------------------------------
-- The term
-- -----------------------------------------------------------------------------
alter table public.leases
  add column if not exists start_date        date,
  add column if not exists end_date          date,
  add column if not exists possession_date   date,
  add column if not exists handover_date     date,
  add column if not exists notice_period_days int,
  add column if not exists lock_in_months     int,
  -- When notice was actually served. Distinct from notice_period_days, which is
  -- only how much notice the agreement requires: one is a term, the other is an
  -- event, and the unit's status depends on the event having happened.
  add column if not exists notice_given_on   date;

alter table public.leases drop constraint if exists leases_term_chk;
alter table public.leases
  add constraint leases_term_chk
  check (start_date is null or end_date is null or end_date >= start_date);

alter table public.leases drop constraint if exists leases_notice_period_chk;
alter table public.leases
  add constraint leases_notice_period_chk
  check (notice_period_days is null or notice_period_days between 0 and 365);

alter table public.leases drop constraint if exists leases_lock_in_chk;
alter table public.leases
  add constraint leases_lock_in_chk
  check (lock_in_months is null or lock_in_months between 0 and 240);


-- -----------------------------------------------------------------------------
-- The ending, and what replaced it
-- -----------------------------------------------------------------------------
alter table public.leases
  add column if not exists renewal_status      renewal_status not null default 'not_started',
  add column if not exists renewal_date        date,
  add column if not exists termination_reason  text,
  -- Set on the NEW lease, pointing back at the one it replaces. A chain of these
  -- is the tenancy's history; nothing is ever overwritten to record a renewal.
  add column if not exists renewed_from_lease_id uuid references public.leases (id) on delete set null;

create index if not exists leases_renewed_from_idx
  on public.leases (renewed_from_lease_id)
  where renewed_from_lease_id is not null;

create index if not exists leases_end_date_idx
  on public.leases (end_date)
  where end_date is not null;

-- A lease cannot renew itself. Longer cycles are still possible in principle,
-- but they cannot be created through the app's renew action, which always
-- points a brand-new row at an existing one.
alter table public.leases drop constraint if exists leases_renewed_from_self_chk;
alter table public.leases
  add constraint leases_renewed_from_self_chk
  check (renewed_from_lease_id is null or renewed_from_lease_id <> id);

comment on column public.leases.renewed_from_lease_id is
  'The agreement this one replaces. Rent periods and payments stay on the agreement they arose under, so each renewal keeps its own history.';


-- -----------------------------------------------------------------------------
-- Registration and who pays what
-- -----------------------------------------------------------------------------
alter table public.leases
  add column if not exists registration_status registration_status not null default 'not_required',
  add column if not exists registration_number text,
  add column if not exists registration_date   date,
  add column if not exists stamp_duty_paid_by  paid_by,
  add column if not exists utilities_paid_by   paid_by,
  add column if not exists brokerage_amount    numeric(14, 2),
  add column if not exists brokerage_paid_by   paid_by,
  add column if not exists parking_slots       int;

alter table public.leases drop constraint if exists leases_brokerage_chk;
alter table public.leases
  add constraint leases_brokerage_chk
  check (brokerage_amount is null or brokerage_amount >= 0);

alter table public.leases drop constraint if exists leases_parking_slots_chk;
alter table public.leases
  add constraint leases_parking_slots_chk
  check (parking_slots is null or parking_slots between 0 and 999);

-- A registration number is meaningless without the status that explains it, and
-- an agreement recorded as registered with no number cannot be looked up.
alter table public.leases drop constraint if exists leases_registration_chk;
alter table public.leases
  add constraint leases_registration_chk
  check (
    registration_status <> 'registered'
    or (registration_number is not null and btrim(registration_number) <> '')
  );


-- -----------------------------------------------------------------------------
-- Units gain the states a person sets by hand
-- -----------------------------------------------------------------------------
alter table public.units
  add column if not exists availability unit_availability not null default 'available',
  add column if not exists availability_note text;

comment on column public.units.availability is
  'The states someone sets deliberately. Vacant / occupied / notice period are NOT stored here — they are derived from the leases on the unit, so the two can never contradict each other.';


-- -----------------------------------------------------------------------------
-- Documents gain an expiry, so they can be chased before they lapse
-- -----------------------------------------------------------------------------
alter table public.documents
  add column if not exists expires_on date;

create index if not exists documents_expires_on_idx
  on public.documents (expires_on)
  where expires_on is not null;


-- =============================================================================
-- Rent-due generation becomes bounded by the term.
--
-- Previously every active lease generated a rent period on its due day for ever,
-- because the data model had no start or end date to bound it (this was
-- ASSUMPTIONS 3.1). Now that it does, a lease generates only within its term:
--
--   * nothing before start_date — so entering next quarter's lease today does
--     not immediately raise rent for a tenancy that has not begun
--   * nothing after end_date — so an expired agreement stops quietly instead of
--     accruing arrears nobody owes
--
-- Leases with no dates behave exactly as before, which is what keeps every
-- existing row and every existing test correct.
--
-- Backfilling arrears for a lease that started in the past is still the owner's
-- explicit "add an earlier rent period" action, not something generation does on
-- its own — raising twelve months of debt as a side effect of typing a start
-- date would be a nasty surprise.
-- =============================================================================
create or replace function public.generate_rent_dues(p_as_of date default current_date)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_period_start date := date_trunc('month', p_as_of)::date;
  v_period_end   date := (date_trunc('month', p_as_of) + interval '1 month' - interval '1 day')::date;
  v_days_in_month int  := extract(day from (date_trunc('month', p_as_of) + interval '1 month' - interval '1 day'))::int;
  v_due          date;
  v_created      int := 0;
  r              record;
begin
  -- Authorization here is the GRANT, not an if-statement (see the note in
  -- 20260730000300_functions.sql); this check is defence in depth.
  if current_setting('request.jwt.claims', true) is not null
     or current_setting('request.jwt.claim.sub', true) is not null then
    if not public.is_owner_admin() then
      raise exception 'generate_rent_dues: not authorized' using errcode = '42501';
    end if;
  end if;

  for r in
    select l.id, l.rent_amount, l.due_day
    from public.leases l
    where l.status = 'active'
      -- Within the term. NULL at either end means "unbounded that way".
      and (l.start_date is null or l.start_date <= v_period_end)
      and (l.end_date   is null or l.end_date   >= v_period_start)
  loop
    v_due := (v_period_start + (least(r.due_day, v_days_in_month) - 1))::date;

    if v_due <> p_as_of then
      continue;
    end if;

    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, 'rent')
    on conflict (lease_id, period_start, kind) do nothing;

    if found then
      v_created := v_created + 1;
    end if;
  end loop;

  return v_created;
end;
$$;
