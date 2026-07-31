-- =============================================================================
-- 20260730000800_electricity.sql
-- Sub-metered electricity: a per-lease rate, an opening and closing meter
-- reading each month, and the resulting amount charged to the tenant alongside
-- rent.
--
-- -----------------------------------------------------------------------------
-- The design decision that matters
--
-- Electricity is billed as a SECOND ROW IN rent_dues for the same period, not as
-- a new kind of debt with its own tables and its own arithmetic.
--
-- That choice buys the whole feature almost for free. FIFO allocation already
-- walks rent_dues oldest-first out of one lease-level payment pool, so an
-- electricity row is settled by a payment exactly the way a rent row is, in the
-- right order, with the carried credit still falling out of the leftover pool.
-- get_follow_up_today() already sums rent_dues, so a tenant who owes only
-- electricity appears on the follow-up list without a line of new logic. The
-- balance breakdown already itemises rent_dues, so "explain this figure to the
-- tenant" keeps working.
--
-- The alternative — a parallel electricity ledger — would have meant a second
-- allocation routine, a second outstanding calculation, a second overdue rule
-- and a rule for which of the two a payment settles first. All of that is
-- avoided by giving rent_dues a `kind` column.
--
-- Ordering within a period is by `kind`, and the enum is declared rent-first so
-- a part payment clears the rent before the electricity. That is deliberate:
-- rent is the obligation that ends a tenancy if unpaid.
-- =============================================================================


do $$ begin
  -- Declaration order is the sort order. Rent must come first: see above.
  create type due_kind as enum ('rent', 'electricity');
exception when duplicate_object then null; end $$;


-- -----------------------------------------------------------------------------
-- rent_dues gains a kind.
--
-- Existing rows are rent, which is what the default backfills them to. The
-- uniqueness rule widens from one row per period to one row per period per kind,
-- so rent-due generation stays idempotent and a month can carry both lines.
-- -----------------------------------------------------------------------------
alter table public.rent_dues
  add column if not exists kind due_kind not null default 'rent';

alter table public.rent_dues drop constraint if exists rent_dues_lease_period_uk;
alter table public.rent_dues drop constraint if exists rent_dues_lease_period_kind_uk;
alter table public.rent_dues
  add constraint rent_dues_lease_period_kind_uk unique (lease_id, period_start, kind);

-- The FIFO walk orders by (due_date, period_start, kind, id); the index follows.
drop index if exists public.rent_dues_lease_due_date_idx;
create index if not exists rent_dues_lease_due_date_idx
  on public.rent_dues (lease_id, due_date, period_start, kind, id);

comment on column public.rent_dues.kind is
  'What this period owes for. Ordered rent-first within a period, so a part payment clears rent before electricity.';


-- -----------------------------------------------------------------------------
-- The rate lives on the lease.
--
-- NULL means this lease is not sub-metered — the electricity UI stays out of the
-- way entirely rather than showing a zero. Each reading snapshots the rate it
-- was charged at, so changing the lease rate never rewrites a month already
-- billed, the same rule rent_dues.amount follows for rent.
-- -----------------------------------------------------------------------------
alter table public.leases
  add column if not exists electricity_rate numeric(10, 2);

alter table public.leases drop constraint if exists leases_electricity_rate_chk;
alter table public.leases
  add constraint leases_electricity_rate_chk check (electricity_rate is null or electricity_rate >= 0);

comment on column public.leases.electricity_rate is
  'Default price per electricity unit for this lease. NULL means electricity is not billed here. Each reading snapshots its own rate, so a change never re-prices a past month.';


-- -----------------------------------------------------------------------------
-- electricity_readings — one pair of meter readings per lease per month.
--
-- units_consumed and amount are GENERATED columns, so the arithmetic cannot
-- drift from the readings it came from. There is no code path — app, script or
-- SQL editor — that can store an amount which does not equal
-- (closing - opening) * rate.
-- -----------------------------------------------------------------------------
create table if not exists public.electricity_readings (
  id              uuid primary key default gen_random_uuid(),
  lease_id        uuid not null references public.leases (id) on delete cascade,
  period_start    date not null,
  period_end      date not null,
  opening_reading numeric(12, 2) not null check (opening_reading >= 0),
  closing_reading numeric(12, 2) not null check (closing_reading >= 0),
  rate_per_unit   numeric(10, 2) not null check (rate_per_unit >= 0),
  units_consumed  numeric(12, 2) generated always as (closing_reading - opening_reading) stored,
  amount          numeric(14, 2) generated always as
                    (round((closing_reading - opening_reading) * rate_per_unit, 2)) stored,
  note            text,
  recorded_by     uuid references public.profiles (id) on delete set null,
  recorded_at     timestamptz not null default now(),
  constraint electricity_readings_lease_period_uk unique (lease_id, period_start),
  -- A meter that has gone backwards is a data-entry error or a replaced meter,
  -- not a negative bill. Either way it needs a human, not a credit note.
  constraint electricity_readings_order_chk check (closing_reading >= opening_reading),
  constraint electricity_readings_period_chk check (period_end >= period_start)
);

create index if not exists electricity_readings_lease_idx
  on public.electricity_readings (lease_id, period_start desc);

comment on table public.electricity_readings is
  'Opening and closing sub-meter readings per lease per month. The charge is derived, never typed, and is mirrored into rent_dues as a row of kind electricity.';


-- -----------------------------------------------------------------------------
-- sync_electricity_due() — keeps the rent_dues mirror row in step.
--
-- SECURITY DEFINER because rent_dues has no client-facing write policy for a
-- property_manager: the charge is a consequence of the reading, so the database
-- writes it, and no role needs permission to write a due directly.
--
-- The due date is copied from that month's rent row when there is one, so both
-- lines fall due together and the FIFO walk sees a stable order. When there is
-- no rent row yet — a reading entered before the rent-due job runs for that
-- month — it is derived from the lease's due_day with the same month-length
-- clamping generate_rent_dues() uses, so the two agree when the rent row does
-- arrive.
-- -----------------------------------------------------------------------------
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

  -- A reading moved to a different month leaves its old mirror row behind.
  if tg_op = 'UPDATE' and new.period_start is distinct from old.period_start then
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
    select l.due_day into v_due_day
      from public.leases l
     where l.id = new.lease_id;

    v_days := extract(
      day from (date_trunc('month', new.period_start) + interval '1 month' - interval '1 day')
    )::int;

    v_due_date := (date_trunc('month', new.period_start)::date
                   + (least(coalesce(v_due_day, 1), v_days) - 1));
  end if;

  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
  values (new.lease_id, new.period_start, new.period_end, v_due_date, new.amount, 'electricity')
  on conflict (lease_id, period_start, kind) do update
    set amount     = excluded.amount,
        period_end = excluded.period_end,
        due_date   = excluded.due_date;

  return new;
end;
$$;

drop trigger if exists sync_electricity_due_trg on public.electricity_readings;
create trigger sync_electricity_due_trg
  after insert or update or delete on public.electricity_readings
  for each row execute function public.sync_electricity_due();

drop trigger if exists audit_electricity_readings on public.electricity_readings;
create trigger audit_electricity_readings
  after insert or update or delete on public.electricity_readings
  for each row execute function public.audit_write();


-- -----------------------------------------------------------------------------
-- Access control for the new table.
--
-- Reading and recording follow the same rule as logging a payment: owner_admin
-- and the property_manager assigned to that property. can_access_lease() is safe
-- to use here — it reads public.leases, a different and already-committed table,
-- so it does not hit the self-reference problem that migration 700 fixed on
-- leases_select.
--
-- Correcting a reading is allowed (a transposed digit is the most likely thing
-- to go wrong); deleting one is owner_admin-only, because deleting the reading
-- silently removes the charge from the tenant's balance.
-- -----------------------------------------------------------------------------
alter table public.electricity_readings enable row level security;

drop policy if exists electricity_readings_select on public.electricity_readings;
create policy electricity_readings_select on public.electricity_readings
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists electricity_readings_insert on public.electricity_readings;
create policy electricity_readings_insert on public.electricity_readings
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
    and recorded_by = auth.uid()
  );

drop policy if exists electricity_readings_update on public.electricity_readings;
create policy electricity_readings_update on public.electricity_readings
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists electricity_readings_delete on public.electricity_readings;
create policy electricity_readings_delete on public.electricity_readings
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- Grants for the new table.
--
-- The grant block in the RLS migration covers only the tables that existed when
-- it ran, and it says so. This is that note being honoured: without these two
-- statements every call against electricity_readings fails with "permission
-- denied", policies notwithstanding.
--
-- Note the asymmetry with the generated columns: units_consumed and amount are
-- GENERATED ALWAYS, so Postgres refuses to grant INSERT or UPDATE on them and
-- the grant is written column-by-column for the writable columns only.
-- -----------------------------------------------------------------------------
do $$
declare
  v_writable text := 'id, lease_id, period_start, period_end, opening_reading, '
                     'closing_reading, rate_per_unit, note, recorded_by, recorded_at';
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on public.electricity_readings from anon';
  end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant select on public.electricity_readings to authenticated';
    execute format('grant insert (%s) on public.electricity_readings to authenticated', v_writable);
    execute format('grant update (%s) on public.electricity_readings to authenticated', v_writable);
    execute 'grant delete on public.electricity_readings to authenticated';
  end if;

  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant select, delete on public.electricity_readings to service_role';
    execute format('grant insert (%s) on public.electricity_readings to service_role', v_writable);
    execute format('grant update (%s) on public.electricity_readings to service_role', v_writable);
  end if;
end $$;


-- =============================================================================
-- Business logic updated for the second kind of due.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- get_lease_balance() — unchanged algorithm, two additions:
--   * the walk orders by kind within a period, so rent settles before
--     electricity
--   * each period carries its kind, and an electricity period carries the
--     readings behind it, so the UI can explain the charge rather than assert it
-- -----------------------------------------------------------------------------
create or replace function public.get_lease_balance(
  p_lease_id uuid,
  p_as_of    date default current_date
)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public, pg_temp
as $$
declare
  v_lease             record;
  v_total_paid        numeric(14, 2) := 0;
  v_pool              numeric(14, 2) := 0;
  v_total_due         numeric(14, 2) := 0;
  v_total_outstanding numeric(14, 2) := 0;
  v_covered           numeric(14, 2);
  v_period_out        numeric(14, 2);
  v_status            text;
  v_periods           jsonb := '[]'::jsonb;
  v_oldest_unpaid     date := null;
  r                   record;
begin
  -- RLS-filtered: not found => lease does not exist OR is not visible to caller.
  select l.id, l.rent_amount, l.due_day, l.status, l.expected_payment_date,
         l.tenant_id, l.unit_id, l.electricity_rate
    into v_lease
  from public.leases l
  where l.id = p_lease_id;

  if not found then
    return null;
  end if;

  -- Step 2: one pool from every payment ever made against this lease.
  select coalesce(sum(pm.amount), 0)
    into v_total_paid
  from public.payments pm
  where pm.lease_id = p_lease_id;

  v_pool := v_total_paid;

  -- Steps 1 + 3 + 4: walk periods oldest-first, filling from the pool.
  -- Tie-break on (period_start, kind, id) so the walk is deterministic and
  -- matches the ordering used by get_follow_up_today().
  for r in
    select rd.id, rd.period_start, rd.period_end, rd.due_date, rd.amount, rd.kind,
           er.opening_reading, er.closing_reading, er.rate_per_unit, er.units_consumed
    from public.rent_dues rd
    left join public.electricity_readings er
      on rd.kind = 'electricity'
     and er.lease_id = rd.lease_id
     and er.period_start = rd.period_start
    where rd.lease_id = p_lease_id
    order by rd.due_date asc, rd.period_start asc, rd.kind asc, rd.id asc
  loop
    v_total_due := v_total_due + r.amount;

    v_covered    := least(r.amount, v_pool);
    v_pool       := v_pool - v_covered;
    v_period_out := r.amount - v_covered;

    v_total_outstanding := v_total_outstanding + v_period_out;

    if v_period_out = 0 then
      v_status := 'paid';
    elsif v_covered > 0 then
      v_status := 'partially_paid';
    else
      v_status := 'unpaid';
    end if;

    if v_period_out > 0 and v_oldest_unpaid is null then
      v_oldest_unpaid := r.due_date;
    end if;

    v_periods := v_periods || jsonb_build_object(
      'rent_due_id',  r.id,
      'kind',         r.kind,
      'period_start', r.period_start,
      'period_end',   r.period_end,
      'due_date',     r.due_date,
      'amount',       r.amount,
      'covered',      v_covered,
      'outstanding',  v_period_out,
      'status',       v_status,
      'overdue',      (v_period_out > 0 and r.due_date < p_as_of),
      'opening_reading', r.opening_reading,
      'closing_reading', r.closing_reading,
      'rate_per_unit',   r.rate_per_unit,
      'units_consumed',  r.units_consumed
    );
  end loop;

  -- Step 5: whatever is left in the pool is a credit carried forward.
  return jsonb_build_object(
    'lease_id',              p_lease_id,
    'as_of',                 p_as_of,
    'lease_status',          v_lease.status,
    'rent_amount',           v_lease.rent_amount,
    'electricity_rate',      v_lease.electricity_rate,
    'total_due',             v_total_due,
    'total_paid',            v_total_paid,
    'total_outstanding',     v_total_outstanding,
    'credit',                v_pool,
    'expected_payment_date', v_lease.expected_payment_date,
    'oldest_unpaid_due_date', v_oldest_unpaid,
    'periods',               v_periods
  );
end;
$$;

comment on function public.get_lease_balance(uuid, date) is
  'FIFO allocation across rent and electricity dues (Spec Section 6). Returns total_outstanding, carried credit and the per-period breakdown. Per-period status is always derived, never stored.';


-- -----------------------------------------------------------------------------
-- get_follow_up_today() — the only change is the cumulative window's ORDER BY,
-- which must stay identical to the walk in get_lease_balance() or the two
-- disagree about which period is the first not fully covered. The randomised
-- cross-check in the test suite is what holds these two in step.
-- -----------------------------------------------------------------------------
create or replace function public.get_follow_up_today(p_as_of date default current_date)
returns table (
  lease_id               uuid,
  tenant_id              uuid,
  tenant_name            text,
  tenant_phone           text,
  property_id            uuid,
  property_name          text,
  unit_label             text,
  rent_amount            numeric,
  total_outstanding      numeric,
  expected_payment_date  date,
  oldest_unpaid_due_date date,
  urgency_date           date,
  days_late              integer,
  lease_status           lease_status,
  reason                 text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped as (
    select l.id            as lease_id,
           l.tenant_id     as tenant_id,
           l.rent_amount   as rent_amount,
           l.expected_payment_date as expected_payment_date,
           l.status        as lease_status,
           u.property_id   as property_id,
           u.label         as unit_label,
           pr.name         as property_name,
           t.name          as tenant_name,
           t.phone         as tenant_phone
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    join public.tenants t     on t.id = l.tenant_id
  ),
  totals as (
    select s.lease_id,
           coalesce((select sum(rd.amount) from public.rent_dues rd
                     where rd.lease_id = s.lease_id), 0) as total_due,
           coalesce((select sum(pm.amount) from public.payments pm
                     where pm.lease_id = s.lease_id), 0) as total_paid
    from scoped s
  ),
  cumulative as (
    select rd.lease_id,
           rd.due_date,
           sum(rd.amount) over (
             partition by rd.lease_id
             order by rd.due_date, rd.period_start, rd.kind, rd.id
             rows between unbounded preceding and current row
           ) as cum_amount
    from public.rent_dues rd
  ),
  first_uncovered as (
    select c.lease_id,
           min(c.due_date) as oldest_unpaid_due_date
    from cumulative c
    join totals tt on tt.lease_id = c.lease_id
    where c.cum_amount > tt.total_paid
    group by c.lease_id
  )
  select s.lease_id,
         s.tenant_id,
         s.tenant_name,
         s.tenant_phone,
         s.property_id,
         s.property_name,
         s.unit_label,
         s.rent_amount,
         greatest(tt.total_due - tt.total_paid, 0)::numeric(14, 2),
         s.expected_payment_date,
         fu.oldest_unpaid_due_date,
         coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date),
         (p_as_of - coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date))::int,
         s.lease_status,
         case
           when s.expected_payment_date is not null
                and s.expected_payment_date < p_as_of then 'expected_date_missed'
           when s.expected_payment_date is not null   then 'expected_date_today'
           else 'overdue_no_expected_date'
         end
  from scoped s
  join totals tt         on tt.lease_id = s.lease_id
  left join first_uncovered fu on fu.lease_id = s.lease_id
  where greatest(tt.total_due - tt.total_paid, 0) > 0
    and (
      (s.expected_payment_date is not null and s.expected_payment_date <= p_as_of)
      or (s.expected_payment_date is null
          and fu.oldest_unpaid_due_date is not null
          and fu.oldest_unpaid_due_date < p_as_of)
    )
  order by coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date) asc,
           greatest(tt.total_due - tt.total_paid, 0) desc,
           s.tenant_name asc;
$$;

comment on function public.get_follow_up_today(date) is
  'Live "Follow up today" list (Spec Section 7.3), covering rent and electricity dues. RLS scopes rows to the caller. Never depends on a scheduled job.';


-- -----------------------------------------------------------------------------
-- generate_rent_dues() — the only change is that it now names its kind
-- explicitly and conflicts on the widened uniqueness rule. Without the new
-- conflict target this function fails outright, because the constraint it used
-- to rely on no longer exists.
-- -----------------------------------------------------------------------------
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
