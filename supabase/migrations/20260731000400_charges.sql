-- =============================================================================
-- 20260731000400_charges.sql
-- CAM, parking, maintenance and anything else charged on top of rent.
--
-- -----------------------------------------------------------------------------
-- The shape, and why
--
-- There are two ways a charge reaches a tenant, and they need different storage:
--
--   RECURRING — "CAM, 18,000, every month". The agreement says it repeats, so
--   what is stored is the RULE, in lease_charges, and rent-due generation raises
--   a line from it each month. Set per lease, so one tenant can have CAM and
--   parking while the next has neither.
--
--   ONE-OFF — "society transfer fee, 5,000, June". There is no rule to store;
--   the charge IS the single line. So it is written straight into rent_dues as a
--   row of kind 'charge' with a label, with no definition behind it.
--
-- Both land in rent_dues, which is what makes them work: FIFO allocation already
-- walks rent_dues oldest-first from one lease-level payment pool, the follow-up
-- list already sums it, and the balance breakdown already itemises it. Electricity
-- proved this pattern in 20260730000800; charges reuse it rather than inventing a
-- third way to owe money.
--
-- Late fees are deliberately absent. Charging interest automatically would raise
-- money against tenants staff had every intention of letting off, and reversing
-- it means deleting a debt. A late fee that someone decides to apply is just a
-- one-off charge, which the above already covers.
--
-- Ordering within a month is rent, then electricity, then charges — a part
-- payment clears the rent first. Charges within a month order by label, so the
-- lines do not shuffle between page loads.
-- =============================================================================

do $$ begin
  create type charge_category as enum
    ('cam', 'parking', 'maintenance', 'amenities', 'utility', 'brokerage', 'other');
exception when duplicate_object then null; end $$;


-- -----------------------------------------------------------------------------
-- rent_dues carries the charge's name and, for a recurring one, its origin.
--
-- label is stored on the due rather than looked up through lease_charge_id
-- because the line has to keep reading correctly after the rule behind it is
-- deleted. Deleting "CAM" from a lease stops it recurring; it does not unbill the
-- eight months already raised, and those lines still have to say what they were.
-- -----------------------------------------------------------------------------
alter table public.rent_dues
  add column if not exists label text,
  add column if not exists lease_charge_id uuid;

comment on column public.rent_dues.label is
  'What this charge is called on the tenant''s ledger. NULL for rent and electricity, which take their name from kind.';


-- -----------------------------------------------------------------------------
-- lease_charges — recurring rules only.
-- -----------------------------------------------------------------------------
create table if not exists public.lease_charges (
  id          uuid primary key default gen_random_uuid(),
  lease_id    uuid not null references public.leases (id) on delete cascade,
  name        text not null,
  category    charge_category not null default 'other',
  amount      numeric(14, 2) not null,
  -- First and last month this applies to, as period starts. NULL end means it
  -- runs until stopped.
  start_month date not null,
  end_month   date,
  -- Stopping a charge is a flag rather than a delete, so the months it already
  -- raised keep an explanation.
  active      boolean not null default true,
  note        text,
  created_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),

  constraint lease_charges_name_not_blank check (btrim(name) <> ''),
  constraint lease_charges_amount_chk     check (amount >= 0),
  constraint lease_charges_month_chk      check (end_month is null or end_month >= start_month),
  -- Months are stored as the first of the month, the same convention
  -- rent_dues.period_start uses. Anything else silently misses comparisons.
  constraint lease_charges_start_is_month check (start_month = date_trunc('month', start_month)::date),
  constraint lease_charges_end_is_month   check (end_month is null or end_month = date_trunc('month', end_month)::date),
  -- One rule per name per lease. Two rows both called "CAM" would raise two CAM
  -- lines every month and read as a bug for months before anyone noticed.
  constraint lease_charges_lease_name_uk  unique (lease_id, name)
);

create index if not exists lease_charges_lease_idx on public.lease_charges (lease_id) where active;

alter table public.rent_dues drop constraint if exists rent_dues_lease_charge_fk;
alter table public.rent_dues
  add constraint rent_dues_lease_charge_fk
  foreign key (lease_charge_id) references public.lease_charges (id) on delete set null;

comment on table public.lease_charges is
  'Recurring charges raised alongside rent each month. One-off charges are not here — they are written directly into rent_dues, because a single line needs no rule behind it.';


-- -----------------------------------------------------------------------------
-- Uniqueness has to widen, because a month can now carry several charge lines.
--
-- The old rule was one row per (lease, period, kind). That is still right for
-- rent and electricity — a month has exactly one of each — but wrong for
-- charges, where CAM and parking are both kind 'charge' in the same month.
-- Three partial unique indexes say precisely that, and each is a usable ON
-- CONFLICT target.
--
-- One-off charges are deliberately left unconstrained: two 5,000 repair
-- recoveries in one month is a real thing that happens.
-- -----------------------------------------------------------------------------
alter table public.rent_dues drop constraint if exists rent_dues_lease_period_kind_uk;

drop index if exists public.rent_dues_rent_uk;
create unique index rent_dues_rent_uk
  on public.rent_dues (lease_id, period_start) where kind = 'rent';

drop index if exists public.rent_dues_electricity_uk;
create unique index rent_dues_electricity_uk
  on public.rent_dues (lease_id, period_start) where kind = 'electricity';

drop index if exists public.rent_dues_charge_uk;
create unique index rent_dues_charge_uk
  on public.rent_dues (lease_id, period_start, lease_charge_id) where lease_charge_id is not null;

-- Matches the FIFO ordering below.
drop index if exists public.rent_dues_lease_due_date_idx;
create index if not exists rent_dues_lease_due_date_idx
  on public.rent_dues (lease_id, due_date, period_start, kind, label, id);


-- -----------------------------------------------------------------------------
-- raise_charge_for_month() — one place that knows how to put a charge on a month.
--
-- SECURITY DEFINER because rent_dues has no client-facing insert policy for a
-- recurring charge: the line is a consequence of the rule, so the database
-- writes it and nobody needs permission to write a due directly.
--
-- The due date is copied from that month's rent line when there is one, so
-- everything for a month falls due together and the FIFO walk sees a stable
-- order; otherwise it is derived from the lease's due_day with the same
-- month-length clamping generate_rent_dues() uses.
-- -----------------------------------------------------------------------------
create or replace function public.raise_charge_for_month(
  p_charge_id    uuid,
  p_period_start date
)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c          record;
  v_due_date date;
  v_due_day  int;
  v_days     int;
  v_end      date := (date_trunc('month', p_period_start) + interval '1 month' - interval '1 day')::date;
begin
  select lc.*, l.due_day into c
  from public.lease_charges lc
  join public.leases l on l.id = lc.lease_id
  where lc.id = p_charge_id;

  if not found or not c.active then
    return false;
  end if;

  if p_period_start < c.start_month
     or (c.end_month is not null and p_period_start > c.end_month) then
    return false;
  end if;

  select rd.due_date into v_due_date
  from public.rent_dues rd
  where rd.lease_id = c.lease_id
    and rd.period_start = p_period_start
    and rd.kind = 'rent';

  if v_due_date is null then
    v_due_day := coalesce(c.due_day, 1);
    v_days := extract(day from v_end)::int;
    v_due_date := (date_trunc('month', p_period_start)::date + (least(v_due_day, v_days) - 1));
  end if;

  insert into public.rent_dues
    (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
  values
    (c.lease_id, p_period_start, v_end, v_due_date, c.amount, 'charge', c.name, c.id)
  -- The WHERE is not optional: inferring a PARTIAL unique index requires
  -- restating its predicate, and without it Postgres reports "no unique or
  -- exclusion constraint matching the ON CONFLICT specification".
  on conflict (lease_id, period_start, lease_charge_id)
    where lease_charge_id is not null do nothing;

  return found;
end;
$$;


-- -----------------------------------------------------------------------------
-- A new recurring charge applies to the CURRENT month straight away.
--
-- Without this, adding CAM on the 20th would silently skip the month it was
-- added in: generation only ever runs on the due day, which has already passed.
--
-- The current month, specifically — not the charge's start_month. Back-dating a
-- charge to January should not, as a side effect of pressing Save, raise a
-- single January line and nothing for February to June: that is neither what the
-- user meant nor a state they can reason about. Earlier months are filled by
-- running generation for them, or as one-off lines, both of which are deliberate.
-- A future-dated charge is left alone entirely; generation will reach it.
--
-- And only if this month has actually been billed. A charge line on a month with
-- no rent line is a bill for half a tenancy: it shows up as arrears before the
-- rent it belongs beside exists. When the month has not been generated yet — a
-- brand-new agreement, or a renewal that starts next month — the right thing is
-- to wait, and let generation raise rent and every charge together on the due
-- day. This is what keeps a renewed agreement genuinely clean on day one.
-- -----------------------------------------------------------------------------
create or replace function public.raise_new_charge_first_month()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_this_month date := date_trunc('month', current_date)::date;
begin
  if new.active
     and new.start_month <= v_this_month
     and (new.end_month is null or new.end_month >= v_this_month)
     and exists (
       select 1 from public.rent_dues rd
       where rd.lease_id = new.lease_id
         and rd.period_start = v_this_month
         and rd.kind = 'rent'
     )
  then
    perform public.raise_charge_for_month(new.id, v_this_month);
  end if;
  return null;
end;
$$;

drop trigger if exists raise_new_charge_trg on public.lease_charges;
create trigger raise_new_charge_trg
  after insert on public.lease_charges
  for each row execute function public.raise_new_charge_first_month();

drop trigger if exists audit_lease_charges on public.lease_charges;
create trigger audit_lease_charges
  after insert or update or delete on public.lease_charges
  for each row execute function public.audit_write();


-- -----------------------------------------------------------------------------
-- The electricity trigger's conflict target moves to the new partial index.
-- Its behaviour is unchanged; without this edit it references a constraint that
-- no longer exists and every meter reading fails.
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


-- -----------------------------------------------------------------------------
-- Generation raises rent and every active recurring charge for the month.
--
-- The return value counts rent periods, not charge lines, so "created 12" keeps
-- meaning "twelve tenancies were billed" rather than varying with how many
-- charges each lease happens to carry.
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
  c              record;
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
      and (l.start_date is null or l.start_date <= v_period_end)
      and (l.end_date   is null or l.end_date   >= v_period_start)
  loop
    v_due := (v_period_start + (least(r.due_day, v_days_in_month) - 1))::date;

    if v_due <> p_as_of then
      continue;
    end if;

    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, 'rent')
    on conflict (lease_id, period_start) where kind = 'rent' do nothing;

    if found then
      v_created := v_created + 1;
    end if;

    -- Charges are raised whether or not the rent line was new, so a charge added
    -- to an already-billed month still appears when generation next runs.
    for c in
      select lc.id
      from public.lease_charges lc
      where lc.lease_id = r.id
        and lc.active
        and lc.start_month <= v_period_start
        and (lc.end_month is null or lc.end_month >= v_period_start)
    loop
      perform public.raise_charge_for_month(c.id, v_period_start);
    end loop;
  end loop;

  return v_created;
end;
$$;


-- =============================================================================
-- The two balance functions learn about labels.
--
-- Their ORDER BY clauses must stay identical to each other or the home screen
-- and the lease page disagree about which period is the first not fully covered.
-- The randomised cross-check in the test suite is what holds them together.
-- =============================================================================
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
  select l.id, l.rent_amount, l.due_day, l.status, l.expected_payment_date,
         l.tenant_id, l.unit_id, l.electricity_rate
    into v_lease
  from public.leases l
  where l.id = p_lease_id;

  if not found then
    return null;
  end if;

  select coalesce(sum(pm.amount), 0)
    into v_total_paid
  from public.payments pm
  where pm.lease_id = p_lease_id;

  v_pool := v_total_paid;

  for r in
    select rd.id, rd.period_start, rd.period_end, rd.due_date, rd.amount, rd.kind, rd.label,
           er.opening_reading, er.closing_reading, er.rate_per_unit, er.units_consumed
    from public.rent_dues rd
    left join public.electricity_readings er
      on rd.kind = 'electricity'
     and er.lease_id = rd.lease_id
     and er.period_start = rd.period_start
    where rd.lease_id = p_lease_id
    order by rd.due_date asc, rd.period_start asc, rd.kind asc,
             coalesce(rd.label, '') asc, rd.id asc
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
      'label',        r.label,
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
             order by rd.due_date, rd.period_start, rd.kind, coalesce(rd.label, ''), rd.id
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


-- -----------------------------------------------------------------------------
-- Access.
--
-- rent_dues gains a narrow opening: a property_manager may add and correct rows
-- of kind 'charge' on leases they can reach — that is the one-off charge feature.
-- They still cannot write a 'rent' row, because fabricating rent is not a charge,
-- it is rewriting the tenancy; that stays with the owner. Deleting any due stays
-- with the owner, since it takes money off a tenant's balance.
-- -----------------------------------------------------------------------------
drop policy if exists rent_dues_insert on public.rent_dues;
create policy rent_dues_insert on public.rent_dues
  for insert to authenticated
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and kind = 'charge'
      and public.can_access_lease(lease_id)
    )
  );

drop policy if exists rent_dues_update on public.rent_dues;
create policy rent_dues_update on public.rent_dues
  for update to authenticated
  using (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and kind = 'charge'
      and public.can_access_lease(lease_id)
    )
  )
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and kind = 'charge'
      and public.can_access_lease(lease_id)
    )
  );

alter table public.lease_charges enable row level security;

drop policy if exists lease_charges_select on public.lease_charges;
create policy lease_charges_select on public.lease_charges
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists lease_charges_insert on public.lease_charges;
create policy lease_charges_insert on public.lease_charges
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists lease_charges_update on public.lease_charges;
create policy lease_charges_update on public.lease_charges
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists lease_charges_delete on public.lease_charges;
create policy lease_charges_delete on public.lease_charges
  for delete to authenticated
  using (public.is_owner_admin());

revoke all on function public.raise_charge_for_month(uuid, date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on public.lease_charges from anon';
    execute 'revoke all on function public.raise_charge_for_month(uuid, date) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant select, insert, update, delete on public.lease_charges to authenticated';
    -- Not granted: raising a line is the trigger's and the job's business, not
    -- something a client asks for directly.
    execute 'revoke all on function public.raise_charge_for_month(uuid, date) from authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant select, insert, update, delete on public.lease_charges to service_role';
    execute 'revoke all on function public.raise_charge_for_month(uuid, date) from service_role';
  end if;
end $$;
