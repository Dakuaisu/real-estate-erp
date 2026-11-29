-- =============================================================================
-- 20260822000100_rent_periods.sql
--
-- Owner decision, 22 August: the app stops holding what rent is worth.
--
-- Rent becomes a REMINDER — one row per lease per month saying "this tenancy
-- owes rent for August", which somebody ticks when the money arrives. The
-- amount, the arrears and the rent history move out of this system entirely.
-- Electricity and charges are untouched: they keep their amounts, their
-- rent_dues rows and their FIFO settlement exactly as before.
--
-- This is step 1 of 5. It only ADDS the table. Nothing reads it and nothing
-- writes it until 20260822000200 re-points generation, and no rent amount is
-- destroyed until 20260822000400, which archives before it drops.
--
-- WHY A TABLE AND NOT A FLAG ON rent_dues
--
--   A rent_dues row of kind 'rent' with amount 0 would be settled the instant
--   it was created — get_lease_balance computes outstanding as
--   greatest(least(amount, paid - due_before), 0) (20260804000700:283-285), and
--   zero is zero. The tick would have to live in a second column that the FIFO
--   walk deliberately ignored, inside the table whose entire purpose is the FIFO
--   walk. Keeping money and reminders in separate tables is the honest shape:
--   rent_dues means "this is owed in rupees", rent_periods means "this month has
--   not been ticked".
--
-- WHAT THIS COSTS, recorded because it is permanent and was decided knowingly.
-- A tick records the lease, the month, who clicked and when. It cannot record
-- how much arrived, on what date the money actually changed hands, or by what
-- mode. "He says he paid 40,000 of 50,000 in cash on the 3rd" has no
-- representation here — `note` is free text and nothing sums it.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The table.
--
-- Shaped like rent_dues where it can be, so the generation loop can swap one for
-- the other without rethinking periods: same month alignment, same
-- (lease_id, period_start) uniqueness that makes generation idempotent, same
-- due_date carrying the clamped day the rent is expected on.
--
-- settled_at is the tick. NULL means outstanding; a timestamp means somebody
-- said the rent for that month is in. settled_by is who said so — nullable,
-- because 20260822000500 back-fills the months that already exist and no person
-- did that.
-- -----------------------------------------------------------------------------
create table if not exists public.rent_periods (
  id           uuid primary key default gen_random_uuid(),
  lease_id     uuid not null references public.leases (id) on delete cascade,
  period_start date not null,
  period_end   date not null,
  due_date     date not null,
  settled_at   timestamptz,
  settled_by   uuid references public.profiles (id) on delete set null,
  note         text,
  created_at   timestamptz not null default now(),

  constraint rent_periods_period_chk check (period_end >= period_start),
  -- Whole calendar months only, mirroring electricity_readings_month_chk
  -- (20260808000400:495). A half-month rent reminder means somebody has
  -- misunderstood what this table is for.
  constraint rent_periods_month_chk check (
    period_start = date_trunc('month', period_start)::date
    and period_end = (date_trunc('month', period_start) + interval '1 month' - interval '1 day')::date
  ),
  -- Somebody cannot have ticked it without there being a time they ticked it.
  constraint rent_periods_settled_chk check (settled_by is null or settled_at is not null),
  -- What makes generation idempotent, exactly as rent_dues_lease_period_kind_uk
  -- does for dues (20260730000800:52).
  constraint rent_periods_lease_period_uk unique (lease_id, period_start)
);

comment on table public.rent_periods is
  'One row per lease per month: does this tenancy owe rent for this month, and has somebody said it is in. Carries no amount — the rent figure is deliberately not held by this system.';

comment on column public.rent_periods.settled_at is
  'NULL means the rent for this month is outstanding. A timestamp is the tick: somebody said the money arrived. It is when they CLICKED, not when the money changed hands — this table cannot record the latter.';

comment on column public.rent_periods.note is
  'Free text against the month — "paid 30,000 of it in cash on the 3rd". Nothing sums this and no balance reads it. It is a memo, not a ledger.';

-- The two questions asked of this table: "what is outstanding on this lease"
-- (lease page, tick UI) and "who is behind" (the follow-up list, portfolio-wide).
create index if not exists rent_periods_lease_idx
  on public.rent_periods (lease_id, period_start desc);

create index if not exists rent_periods_unsettled_idx
  on public.rent_periods (due_date, lease_id)
  where settled_at is null;


-- -----------------------------------------------------------------------------
-- 2. Row-level security.
--
-- Modelled on payments (20260730000200:338-362), because a tick is the same act
-- as logging a payment: the manager who collects the rent is the one who says it
-- arrived, and only the owner may undo it.
--
--   select  anyone who can reach the lease
--   insert  owner only. Reminders are created by generation, not by hand; the
--           one human case is the owner adding a month that predates go-live,
--           which mirrors "Add an earlier rent period" for dues.
--   update  owner and the assigned manager — THIS IS THE TICK.
--   delete  owner only, matching payments_delete.
-- -----------------------------------------------------------------------------
alter table public.rent_periods enable row level security;

drop policy if exists rent_periods_select on public.rent_periods;
create policy rent_periods_select on public.rent_periods
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists rent_periods_insert on public.rent_periods;
create policy rent_periods_insert on public.rent_periods
  for insert to authenticated
  with check (public.is_owner_admin() and public.can_access_lease(lease_id));

drop policy if exists rent_periods_update on public.rent_periods;
create policy rent_periods_update on public.rent_periods
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists rent_periods_delete on public.rent_periods;
create policy rent_periods_delete on public.rent_periods
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- 3. Column scope, because RLS has none.
--
-- The update policy above lets a manager write the row. It cannot stop them
-- writing the WRONG columns — re-pointing a reminder at another lease, or
-- moving it to a different month to make an arrear disappear. Same reasoning and
-- same shape as enforce_lease_update_column_scope (20260808000700:262-337): a
-- blacklist for managers, everything for the owner, and a pass for genuine
-- database jobs that have no request role at all.
--
-- settled_by is forced to the caller rather than trusted, so a tick is always
-- filed under the person who clicked it. That is the whole evidentiary value of
-- the tick and it is thin enough already.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_rent_period_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role  app_role := public.current_app_role();
  v_actor uuid      := auth.uid();
begin
  -- pg_cron, the migration runner, generation. No request role, no JWT.
  if public.request_role_name() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    if new.settled_at is not null and new.settled_by is null then
      new.settled_by := v_actor;
    end if;
    return new;
  end if;

  if v_role <> 'property_manager' then
    raise exception 'Not authorized to change a rent reminder' using errcode = '42501';
  end if;

  if tg_op = 'INSERT' then
    raise exception
      'Rent reminders are raised by the system, not by hand. Ask the owner to add an earlier month'
      using errcode = '42501';
  end if;

  if new.id           is distinct from old.id
     or new.lease_id     is distinct from old.lease_id
     or new.period_start is distinct from old.period_start
     or new.period_end   is distinct from old.period_end
     or new.due_date     is distinct from old.due_date
     or new.created_at   is distinct from old.created_at
  then
    raise exception
      'A rent reminder belongs to one agreement and one month, and neither can be edited'
      using errcode = '42501';
  end if;

  -- Un-ticking is the owner's call: it is the only action here that removes a
  -- record of somebody having said the money arrived.
  if old.settled_at is not null and new.settled_at is null then
    raise exception 'Only the owner can undo a rent tick' using errcode = '42501';
  end if;

  if new.settled_at is not null then
    new.settled_by := v_actor;
  end if;

  return new;
end;
$$;

comment on function public.enforce_rent_period_scope() is
  'Column scope for rent_periods. A manager may tick a month and leave a note; they may not move a reminder to another lease or month, and they may not un-tick. settled_by is always the caller.';

drop trigger if exists enforce_rent_period_scope_trg on public.rent_periods;
create trigger enforce_rent_period_scope_trg
  before insert or update on public.rent_periods
  for each row execute function public.enforce_rent_period_scope();


-- -----------------------------------------------------------------------------
-- 4. Audit, and grants.
--
-- A tick is the only evidence that rent was received. It is audited for the same
-- reason payments are (20260730000400:64-67).
-- -----------------------------------------------------------------------------
drop trigger if exists audit_rent_periods on public.rent_periods;
create trigger audit_rent_periods
  after insert or update or delete on public.rent_periods
  for each row execute function public.audit_write();

revoke all on public.rent_periods from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on public.rent_periods from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant select, insert, update, delete on public.rent_periods to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant select, insert, update, delete on public.rent_periods to service_role';
  end if;
end $$;
