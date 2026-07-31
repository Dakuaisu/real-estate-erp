-- =============================================================================
-- 20260730000300_functions.sql
-- Core business logic (Build Spec Section 6) + the live "Follow up today" query
-- (Section 7.3) + scheduled-job bodies (Section 6 / 7.4).
--
-- All of it lives in Postgres. There is no application server.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- get_lease_balance(p_lease_id) — FIFO rent allocation.
--
-- Algorithm (Section 6):
--   1. rent_dues for the lease, ordered by due_date ascending
--   2. sum of all payments for the lease becomes a single running pool
--      (payments are lease-level; ordering them by paid_date does not change
--      the sum, so the pool is order-independent by construction)
--   3. walk periods oldest-first: covered = min(period.amount, remaining_pool)
--   4. total_outstanding = sum of each period's (amount - covered)
--   5. anything left in the pool afterwards is a CREDIT. Because payments are
--      never allocated to a specific rent_due, that credit is automatically
--      consumed by the next rent_due this lease generates — the next call to
--      this function simply has a larger pool to walk. No manual
--      reconciliation, no reallocation step, nothing to run.
--   6. returns total_outstanding AND the per-period breakdown
--
-- Per-period status is DERIVED here on every call and never stored.
--
-- SECURITY INVOKER on purpose: RLS on leases/rent_dues/payments applies to the
-- caller, so a property_manager calling this over RPC for a lease outside their
-- assignments gets NULL back (the lease row is invisible to them) rather than
-- another property's figures.
--
-- Returns jsonb so the whole result crosses supabase.rpc() in one shape.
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
         l.tenant_id, l.unit_id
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
  -- Tie-break on (period_start, id) so the walk is deterministic and matches
  -- the ordering used by get_follow_up_today().
  for r in
    select rd.id, rd.period_start, rd.period_end, rd.due_date, rd.amount
    from public.rent_dues rd
    where rd.lease_id = p_lease_id
    order by rd.due_date asc, rd.period_start asc, rd.id asc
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
      'period_start', r.period_start,
      'period_end',   r.period_end,
      'due_date',     r.due_date,
      'amount',       r.amount,
      'covered',      v_covered,
      'outstanding',  v_period_out,
      'status',       v_status,
      'overdue',      (v_period_out > 0 and r.due_date < p_as_of)
    );
  end loop;

  -- Step 5: whatever is left in the pool is a credit carried forward.
  return jsonb_build_object(
    'lease_id',              p_lease_id,
    'as_of',                 p_as_of,
    'lease_status',          v_lease.status,
    'rent_amount',           v_lease.rent_amount,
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
  'FIFO rent allocation (Spec Section 6). Returns total_outstanding, carried credit and the per-period breakdown. Per-period status is always derived, never stored.';


-- -----------------------------------------------------------------------------
-- get_follow_up_today() — the Property Manager home screen (Section 7.3).
--
-- Computed live on every call; nothing here depends on a background job having
-- run. Set-based rather than a per-lease loop so 700+ properties stay fast.
--
-- Equivalence with get_lease_balance(): FIFO redistributes coverage between
-- periods but never changes the totals, so
--     total_outstanding = greatest(sum(dues) - sum(payments), 0)
-- and a period is "not yet fully covered" exactly when the running total of
-- period amounts (in the same FIFO order) exceeds total payments. Both facts are
-- asserted against get_lease_balance() in the test suite.
--
-- SECURITY INVOKER: RLS scopes a property_manager to their assigned properties
-- and gives owner_admin / accountant the whole portfolio, with no role logic
-- here at all.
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
             order by rd.due_date, rd.period_start, rd.id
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
      -- expected payment date on file and it is today or has passed
      (s.expected_payment_date is not null and s.expected_payment_date <= p_as_of)
      -- or plain overdue with no expected date on file
      or (s.expected_payment_date is null
          and fu.oldest_unpaid_due_date is not null
          and fu.oldest_unpaid_due_date < p_as_of)
    )
  -- Urgency: oldest overdue / earliest missed expected date first.
  order by coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date) asc,
           greatest(tt.total_due - tt.total_paid, 0) desc,
           s.tenant_name asc;
$$;

comment on function public.get_follow_up_today(date) is
  'Live "Follow up today" list (Spec Section 7.3). RLS scopes rows to the caller. Never depends on a scheduled job.';


-- -----------------------------------------------------------------------------
-- generate_rent_dues(p_as_of) — the one required scheduled job (Section 6).
--
-- Runs daily and creates the period for every active lease whose due_day lands
-- on p_as_of, which is how "monthly, on its due_day" works when due_day varies
-- per lease. due_day is clamped to the length of the month, so due_day = 31
-- produces 28/29/30 Feb-style dates correctly.
--
-- Idempotent via the (lease_id, period_start) unique constraint — re-running it
-- on the same day is a no-op.
--
-- amount is snapshotted from leases.rent_amount at generation time, so a later
-- escalation never rewrites an already-generated period (Section 6, rules).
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
  -- Authorization here is the GRANT, not an if-statement: EXECUTE is revoked
  -- from PUBLIC, anon and authenticated at the bottom of this file, so the only
  -- caller is the database owner — which is what pg_cron runs as, and what the
  -- SQL editor runs as for a manual backfill.
  --
  -- The check below is defence in depth in case EXECUTE is ever granted to an
  -- API role. It cannot use current_user: inside a SECURITY DEFINER function
  -- that is the definer, not the caller. The presence of a PostgREST request
  -- context is what identifies an API call, and it catches `anon` too (which has
  -- no auth.uid() and would slip past a "no JWT means it must be cron" check).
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

    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount)
    values (r.id, v_period_start, v_period_end, v_due, r.rent_amount)
    on conflict (lease_id, period_start) do nothing;

    if found then
      v_created := v_created + 1;
    end if;
  end loop;

  return v_created;
end;
$$;

comment on function public.generate_rent_dues(date) is
  'Creates the current period rent_due for every active lease whose due_day falls on p_as_of. Idempotent. Scheduled daily via pg_cron.';


-- -----------------------------------------------------------------------------
-- resolve_expected_payment_dates(p_as_of) — OPTIONAL nightly job (Section 7.4).
--
-- For leases whose expected_payment_date has passed: log the outcome to the
-- append-only history and clear the date. Purely a historical record — the live
-- follow-up list in 7.3 is correct whether or not this has ever run.
--
-- SECURITY DEFINER so pg_cron can write expected_payment_history, which has no
-- client-facing insert policy at all.
-- -----------------------------------------------------------------------------
create or replace function public.resolve_expected_payment_dates(p_as_of date default current_date)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_balance     jsonb;
  v_outstanding numeric(14, 2);
  v_resolved    int := 0;
  r             record;
begin
  -- Same reasoning as generate_rent_dues(): the grant is the control, this is
  -- defence in depth.
  if current_setting('request.jwt.claims', true) is not null
     or current_setting('request.jwt.claim.sub', true) is not null then
    if not public.is_owner_admin() then
      raise exception 'resolve_expected_payment_dates: not authorized' using errcode = '42501';
    end if;
  end if;

  for r in
    select l.id, l.tenant_id, l.expected_payment_date
    from public.leases l
    where l.expected_payment_date is not null
      and l.expected_payment_date < p_as_of
  loop
    v_balance     := public.get_lease_balance(r.id, p_as_of);
    v_outstanding := coalesce((v_balance ->> 'total_outstanding')::numeric, 0);

    insert into public.expected_payment_history
      (lease_id, tenant_id, expected_date, balance_at_time, outcome, resolved_at)
    values
      (r.id, r.tenant_id, r.expected_payment_date, v_outstanding,
       (case when v_outstanding <= 0 then 'kept' else 'missed' end)::expected_payment_outcome,
       now());

    update public.leases
       set expected_payment_date = null
     where id = r.id;

    v_resolved := v_resolved + 1;
  end loop;

  return v_resolved;
end;
$$;

comment on function public.resolve_expected_payment_dates(date) is
  'Optional nightly job (Spec Section 7.4): logs kept/missed outcome for elapsed expected payment dates and clears the date.';


-- Postgres grants EXECUTE on new functions to PUBLIC by default, so every
-- function defined in this file starts out reachable by anon. Take that away
-- first, then grant deliberately.
--
-- Neither job function is exposed to the app at all — not to authenticated, and
-- not to service_role either. They are scheduled work, callable only by the
-- database owner, which is what pg_cron runs as. If a backfill is ever needed,
-- run it from the Supabase SQL editor (also the database owner):
--     select public.generate_rent_dues('2026-08-05');
revoke all on function public.generate_rent_dues(date) from public;
revoke all on function public.resolve_expected_payment_dates(date) from public;
revoke all on function public.get_lease_balance(uuid, date) from public;
revoke all on function public.get_follow_up_today(date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.generate_rent_dues(date) from anon';
    execute 'revoke all on function public.resolve_expected_payment_dates(date) from anon';
    execute 'revoke all on function public.get_lease_balance(uuid, date) from anon';
    execute 'revoke all on function public.get_follow_up_today(date) from anon';
  end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.generate_rent_dues(date) from authenticated';
    execute 'revoke all on function public.resolve_expected_payment_dates(date) from authenticated';

    -- These two are the app's read path and are RLS-scoped (SECURITY INVOKER).
    execute 'grant execute on function public.get_lease_balance(uuid, date) to authenticated';
    execute 'grant execute on function public.get_follow_up_today(date) to authenticated';
  end if;

  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'revoke all on function public.generate_rent_dues(date) from service_role';
    execute 'revoke all on function public.resolve_expected_payment_dates(date) from service_role';

    execute 'grant execute on function public.get_lease_balance(uuid, date) to service_role';
    execute 'grant execute on function public.get_follow_up_today(date) to service_role';
  end if;
end $$;
