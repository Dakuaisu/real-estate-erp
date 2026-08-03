-- =============================================================================
-- 20260804000700_revocation_and_grants.sql
--
-- Revoking a staff member's access did not actually stop them, and it destroyed
-- something to compensate.
--
-- setAccessRevoked() bans the account in GoTrue, which blocks sign-in and
-- getUser(). PostgREST does neither: it validates the access token's SIGNATURE
-- and EXPIRY and nothing else — it never consults the ban list. So a banned
-- owner_admin or accountant keeps full portfolio access, through direct
-- PostgREST calls, for the rest of that token's life. The application then
-- deleted every property_assignments row for the user, which mitigates this for
-- a MANAGER only, and does so by permanently destroying access-control
-- configuration that nothing can restore: un-revoking lifts the ban and gives
-- back an empty portfolio, silently.
--
-- Both halves are fixed by putting revocation where authorization already lives.
-- current_app_role() is the root of every policy in this schema; a revoked
-- profile now has no role, so `= 'property_manager'` is NULL, is_owner_admin()
-- is false, has_portfolio_wide_read() is false, and every id set is empty. RLS
-- denies the revoked user on the very next statement, valid token or not.
--
-- With that in place the deletion is unnecessary, and 20260804000800 removes it
-- from the server action — so reinstating somebody restores exactly what they
-- had.
--
-- The three helpers that read auth.uid() WITHOUT going through a role check are
-- updated to go through current_actor() instead. They are the only paths that
-- could otherwise answer for a revoked user:
--
--   my_assigned_property_ids()  reads property_assignments directly
--   my_property_ids()           manager branch, reads property_assignments
--   my_tenant_ids()             the created-by and unleased branches
--   tenants_select              its created_by disjunct
--
-- profiles_select keeps its bare `id = auth.uid()`, deliberately. A revoked user
-- reading their own profile row is how the application knows who they are in
-- order to show them the door, and it discloses nothing they did not already
-- know about themselves.
-- =============================================================================

alter table public.profiles
  add column if not exists access_revoked_at timestamptz;

comment on column public.profiles.access_revoked_at is
  'When access was withdrawn. Non-null means current_app_role() returns NULL, so every policy denies this user immediately rather than waiting for their access token to expire. Property assignments are kept, so reinstating restores them.';

create index if not exists profiles_revoked_idx
  on public.profiles (access_revoked_at) where access_revoked_at is not null;


-- ---------------------------------------------------------------------------
-- Who is calling, if they are still allowed to call. NULL for anybody else,
-- which is what makes `= (select public.current_actor())` deny by default.
-- ---------------------------------------------------------------------------
create or replace function public.current_actor()
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id
  from public.profiles p
  where p.id = (select auth.uid())
    and p.access_revoked_at is null;
$$;

comment on function public.current_actor() is
  'The calling user, or NULL if they have no profile or their access has been revoked. The single point every id-set helper asks.';

revoke all on function public.current_actor() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.current_actor() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.current_actor() to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.current_actor() to service_role';
  end if;
end $$;


create or replace function public.current_app_role()
returns app_role
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.role
  from public.profiles p
  where p.id = (select auth.uid())
    and p.access_revoked_at is null;
$$;

comment on function public.current_app_role() is
  'The caller''s application role, or NULL if they have no profile or their access has been revoked. Every policy in this schema is rooted here.';


create or replace function public.my_assigned_property_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select pa.property_id
  from public.property_assignments pa
  where pa.user_id = (select public.current_actor());
$$;


create or replace function public.my_property_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- owner_admin and accountant see the whole portfolio.
  select p.id
  from public.properties p
  where (select public.has_portfolio_wide_read())
  union all
  -- a property_manager sees exactly what they are assigned.
  select pa.property_id
  from public.property_assignments pa
  where not (select public.has_portfolio_wide_read())
    and pa.user_id = (select public.current_actor());
$$;


create or replace function public.my_tenant_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- Tenants leasing a property the caller can reach.
  select public.my_leased_tenant_ids()
  union
  -- Tenants the caller entered. Reads tenants, but only ever as one branch of a
  -- union in a policy that also passes on created_by directly, so a row being
  -- inserted is never judged by this.
  select t.id from public.tenants t where t.created_by = (select public.current_actor())
  union
  -- Nobody's tenant yet: a prospective tenant the office has entered. Gated on
  -- the caller still being staff — this branch is the one place in the schema
  -- that hands out rows without asking anything about the caller at all.
  select t.id from public.tenants t
  where (select public.current_actor()) is not null
    and t.id not in (select public.leased_tenant_ids());
$$;


drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or created_by = (select public.current_actor())
    or id in (select public.my_tenant_ids())
  );


-- =============================================================================
-- leased_tenant_ids() was executable by every signed-in user.
--
-- It is an internal helper for my_tenant_ids()'s "not leased by anyone" branch,
-- and it deliberately ignores RLS — `select distinct tenant_id from leases`,
-- the whole business. It was granted to authenticated, so any signed-in user
-- could POST /rpc/leased_tenant_ids and receive every leased tenant's UUID plus
-- an exact head count of the portfolio.
--
-- It returns opaque identifiers and nothing else, and under the shared-tenant
-- model a manager may legitimately reach many of those tenants anyway — but
-- portfolio size and identifier enumeration is still more than this helper needs
-- to hand out.
--
-- my_tenant_ids() keeps working because it is SECURITY DEFINER and owned by the
-- same role, so it calls this with the owner's privileges rather than the
-- caller's. That is exactly the property a helper like this should have: usable
-- from inside the policies that need it, unreachable from outside.
-- =============================================================================
revoke all on function public.leased_tenant_ids() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.leased_tenant_ids() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.leased_tenant_ids() from authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'revoke all on function public.leased_tenant_ids() from service_role';
  end if;
end $$;

-- Same reasoning, same shape: my_leased_tenant_ids() is only ever a branch of
-- my_tenant_ids().
revoke all on function public.my_leased_tenant_ids() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.my_leased_tenant_ids() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.my_leased_tenant_ids() from authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'revoke all on function public.my_leased_tenant_ids() from service_role';
  end if;
end $$;


-- =============================================================================
-- get_lease_balance() returned every period ever raised.
--
-- 20260802000100 was written because an unbounded lease page was a real problem
-- at ten years of history, and get_lease_page() caps its ledger at 36 periods
-- and reports periods_omitted so the screen can say "showing the most recent".
-- The home screen's balance breakdown calls get_lease_balance() directly, which
-- had no cap and no periods_omitted — so BalanceBreakdown.tsx read
-- `periods_omitted ?? 0`, always got 0, and silently rendered the entire
-- history with no note. Measured: 120 periods returned, periods_omitted absent.
--
-- The cap goes on the function rather than on the caller, so the safe answer is
-- the default one. Totals are unaffected — they are summed over everything, and
-- only the array that gets serialised into the response is trimmed.
--
-- get_lease_page passes NULL to keep the whole array, because it does its own
-- clamping with its own caller-supplied limit and needs the true total to
-- report what it left off.
-- =============================================================================
drop function if exists public.get_lease_balance(uuid, date);

create or replace function public.get_lease_balance(
  p_lease_id     uuid,
  p_as_of        date default current_date,
  p_period_limit int  default 36
)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with lease as (
    select l.id, l.rent_amount, l.status, l.expected_payment_date, l.electricity_rate
    from public.leases l
    where l.id = p_lease_id
  ),
  pool as (
    select coalesce(sum(pm.amount), 0)::numeric(14, 2) as paid
    from public.payments pm
    where pm.lease_id = p_lease_id
  ),
  ordered as (
    select rd.id, rd.period_start, rd.period_end, rd.due_date, rd.amount, rd.kind, rd.label,
           er.opening_reading, er.closing_reading, er.rate_per_unit, er.units_consumed,
           row_number() over w as seq,
           coalesce(sum(rd.amount) over (w rows between unbounded preceding and 1 preceding), 0)
             as due_before
    from public.rent_dues rd
    left join public.electricity_readings er
      on rd.kind = 'electricity'
     and er.lease_id = rd.lease_id
     and er.period_start = rd.period_start
    where rd.lease_id = p_lease_id
    window w as (order by rd.due_date asc, rd.period_start asc, rd.kind asc,
                          coalesce(rd.label, '') asc, rd.id asc)
  ),
  allocated as (
    select o.*,
           greatest(least(o.amount, (select paid from pool) - o.due_before), 0)::numeric(14, 2)
             as covered
    from ordered o
  ),
  settled as (
    select a.*, (a.amount - a.covered)::numeric(14, 2) as outstanding
    from allocated a
  ),
  totals as (
    select coalesce(sum(amount), 0)::numeric(14, 2)      as total_due,
           coalesce(sum(outstanding), 0)::numeric(14, 2) as total_outstanding,
           min(due_date) filter (where outstanding > 0)  as oldest_unpaid,
           count(*)::int                                 as period_count,
           coalesce(jsonb_agg(jsonb_build_object(
             'rent_due_id',  id,
             'kind',         kind,
             'label',        label,
             'period_start', period_start,
             'period_end',   period_end,
             'due_date',     due_date,
             'amount',       amount,
             'covered',      covered,
             'outstanding',  outstanding,
             'status',       case when outstanding = 0 then 'paid'
                                  when covered > 0     then 'partially_paid'
                                  else 'unpaid' end,
             'overdue',      (outstanding > 0 and due_date < p_as_of),
             'opening_reading', opening_reading,
             'closing_reading', closing_reading,
             'rate_per_unit',   rate_per_unit,
             'units_consumed',  units_consumed
           ) order by seq), '[]'::jsonb) as periods
    from settled
  )
  select jsonb_build_object(
    'lease_id',              p_lease_id,
    'as_of',                 p_as_of,
    'lease_status',          l.status,
    'rent_amount',           l.rent_amount,
    'electricity_rate',      l.electricity_rate,
    'total_due',             t.total_due,
    'total_paid',            (select paid from pool),
    'total_outstanding',     t.total_outstanding,
    'credit',                greatest((select paid from pool) - t.total_due, 0)::numeric(14, 2),
    'oldest_unpaid_due_date',t.oldest_unpaid,
    'expected_payment_date', l.expected_payment_date,
    -- The tail, because the periods still owed are the recent ones. NULL means
    -- everything: greatest(null, 0) is 0 in Postgres, not null, so the null case
    -- has to be spelled out or asking for the whole ledger returns none of it.
    'periods',               case when p_period_limit is null then t.periods
                                  else public.jsonb_tail(t.periods, greatest(p_period_limit, 0)) end,
    'periods_omitted',       case when p_period_limit is null then 0
                                  else greatest(t.period_count - greatest(p_period_limit, 0), 0) end
  )
  from lease l cross join totals t;
$$;

comment on function public.get_lease_balance(uuid, date, int) is
  'FIFO allocation of every payment against every due period, oldest first. Totals cover the whole history; the periods array is capped at p_period_limit (NULL for all) with periods_omitted saying what was left off.';

revoke all on function public.get_lease_balance(uuid, date, int) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_lease_balance(uuid, date, int) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_lease_balance(uuid, date, int) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_lease_balance(uuid, date, int) to service_role';
  end if;
end $$;


-- ---------------------------------------------------------------------------
-- get_lease_page(), unchanged except for the one line that asks
-- get_lease_balance() for everything.
--
-- Without this it would inherit the new 36-period default and then clamp the
-- already-clamped array, reporting periods_omitted against 36 rather than
-- against the real history — the screen would say "showing the most recent 36"
-- while quietly believing that is all there is.
-- ---------------------------------------------------------------------------
create or replace function public.get_lease_page(
  p_lease_id      uuid,
  p_payment_limit int default 50,
  p_period_limit  int default 36,
  p_history_limit int default 10,
  p_deposit_limit int default 20
)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with bounds as (
    select greatest(p_payment_limit, 0) as payments,
           greatest(p_period_limit,  0) as periods,
           greatest(p_history_limit, 0) as history,
           greatest(p_deposit_limit, 0) as deposits
  ),
  lease as (
    select l.*,
           t.id as t_id, t.name as t_name, t.phone as t_phone,
           u.id as u_id, u.label as u_label,
           pr.id as pr_id, pr.name as pr_name
    from public.leases l
    left join public.tenants t     on t.id = l.tenant_id
    left join public.units u       on u.id = l.unit_id
    left join public.properties pr on pr.id = u.property_id
    where l.id = p_lease_id
  ),
  bal as (
    -- NULL: the whole array. get_lease_balance now caps at 36 by default so the
    -- home screen is safe without asking, but this function does its own
    -- clamping against a caller-supplied limit and needs the true count to say
    -- what it left off.
    select public.get_lease_balance(p_lease_id, current_date, null) as b
  ),
  dep as (
    select public.get_lease_deposit(p_lease_id) as d
  ),
  payment_count as (
    select count(*)::int as n from public.payments p where p.lease_id = p_lease_id
  ),
  history_count as (
    select count(*)::int as n
    from public.leases hl
    where hl.unit_id = (select unit_id from lease)
  )
  select jsonb_build_object(
    'lease', jsonb_build_object(
      'id', l.id,
      'rent_amount', l.rent_amount,
      'due_day', l.due_day,
      'deposit', l.deposit,
      'escalation_terms', l.escalation_terms,
      'electricity_rate', l.electricity_rate,
      'expected_payment_date', l.expected_payment_date,
      'status', l.status,
      'start_date', l.start_date,
      'end_date', l.end_date,
      'possession_date', l.possession_date,
      'handover_date', l.handover_date,
      'notice_period_days', l.notice_period_days,
      'lock_in_months', l.lock_in_months,
      'notice_given_on', l.notice_given_on,
      'renewal_status', l.renewal_status,
      'renewal_date', l.renewal_date,
      'termination_reason', l.termination_reason,
      'renewed_from_lease_id', l.renewed_from_lease_id,
      'registration_status', l.registration_status,
      'registration_number', l.registration_number,
      'registration_date', l.registration_date,
      'stamp_duty_paid_by', l.stamp_duty_paid_by,
      'utilities_paid_by', l.utilities_paid_by,
      'brokerage_amount', l.brokerage_amount,
      'brokerage_paid_by', l.brokerage_paid_by,
      'parking_slots', l.parking_slots,
      'tenants', case when l.t_id is null then null else
        jsonb_build_object('id', l.t_id, 'name', l.t_name, 'phone', l.t_phone) end,
      'units', case when l.u_id is null then null else
        jsonb_build_object('id', l.u_id, 'label', l.u_label,
          'properties', case when l.pr_id is null then null else
            jsonb_build_object('id', l.pr_id, 'name', l.pr_name) end) end
    ),

    -- Totals over the whole history; only the tail of the ledger is sent, with
    -- a count of what was left off so the screen can say so.
    'balance', case when (select b from bal) is null then null else
      ((select b from bal) - 'periods')
      || jsonb_build_object(
           'periods', public.jsonb_tail((select b->'periods' from bal), (select periods from bounds)),
           'periods_omitted', greatest(
             jsonb_array_length((select b->'periods' from bal)) - (select periods from bounds),
             0)
         )
    end,

    -- Same treatment for the deposit ledger, except its entries already come
    -- back newest-first, so the interesting end is the head.
    'deposit', case when (select d from dep) is null then null else
      ((select d from dep) - 'entries')
      || jsonb_build_object(
           'entries', public.jsonb_head((select d->'entries' from dep), (select deposits from bounds)),
           'entries_total', jsonb_array_length((select d->'entries' from dep)),
           'entries_omitted', greatest(
             jsonb_array_length((select d->'entries' from dep)) - (select deposits from bounds),
             0)
         )
    end,

    'payments', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', pm.id, 'lease_id', pm.lease_id, 'amount', pm.amount,
               'paid_date', pm.paid_date, 'mode', pm.mode,
               'logged_by', pm.logged_by, 'created_at', pm.created_at)
               order by pm.paid_date desc, pm.created_at desc)
      from (
        select * from public.payments p
        where p.lease_id = p_lease_id
        order by p.paid_date desc, p.created_at desc
        limit (select payments from bounds)
      ) pm
    ), '[]'::jsonb),
    'payments_total', (select n from payment_count),

    'expected_payment_history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', h.id, 'lease_id', h.lease_id, 'tenant_id', h.tenant_id,
               'expected_date', h.expected_date, 'balance_at_time', h.balance_at_time,
               'outcome', h.outcome, 'resolved_at', h.resolved_at)
               order by h.resolved_at desc)
      from (
        select * from public.expected_payment_history eph
        where eph.lease_id = p_lease_id
        order by eph.resolved_at desc limit 6
      ) h
    ), '[]'::jsonb),

    'electricity_readings', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'lease_id', r.lease_id,
               'period_start', r.period_start, 'period_end', r.period_end,
               'opening_reading', r.opening_reading, 'closing_reading', r.closing_reading,
               'rate_per_unit', r.rate_per_unit, 'units_consumed', r.units_consumed,
               'amount', r.amount, 'note', r.note,
               'recorded_by', r.recorded_by, 'recorded_at', r.recorded_at)
               order by r.period_start desc)
      from (
        select * from public.electricity_readings er
        where er.lease_id = p_lease_id
        order by er.period_start desc limit 12
      ) r
    ), '[]'::jsonb),

    -- Charge rules are one row per recurring charge on the lease, a handful at
    -- most, so this one is deliberately not capped.
    'charges', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', lc.id, 'lease_id', lc.lease_id, 'name', lc.name,
               'category', lc.category, 'amount', lc.amount,
               'start_month', lc.start_month, 'end_month', lc.end_month,
               'active', lc.active, 'note', lc.note,
               'created_by', lc.created_by, 'created_at', lc.created_at)
               order by lc.name)
      from public.lease_charges lc where lc.lease_id = p_lease_id
    ), '[]'::jsonb),

    'parties', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', lp.id, 'lease_id', lp.lease_id, 'role', lp.role,
               'name', lp.name, 'phone', lp.phone, 'email', lp.email,
               'id_proof_type', lp.id_proof_type, 'id_proof_number', lp.id_proof_number,
               'note', lp.note, 'created_by', lp.created_by, 'created_at', lp.created_at)
               order by lp.role, lp.name)
      from public.lease_parties lp where lp.lease_id = p_lease_id
    ), '[]'::jsonb),

    'agreement_history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', h.id, 'start_date', h.start_date, 'end_date', h.end_date,
               'rent_amount', h.rent_amount, 'status', h.status,
               'renewal_status', h.renewal_status,
               'termination_reason', h.termination_reason,
               'renewed_from_lease_id', h.renewed_from_lease_id,
               'tenants', jsonb_build_object('name', h.tenant_name))
               order by h.start_date desc nulls last, h.created_at desc)
      from (
        select hl.*, ht.name as tenant_name
        from public.leases hl
        join public.tenants ht on ht.id = hl.tenant_id
        where hl.unit_id = l.unit_id
        order by hl.start_date desc nulls last, hl.created_at desc
        limit (select history from bounds)
      ) h
    ), '[]'::jsonb),
    'agreement_history_total', (select n from history_count)
  )
  from lease l;
$$;
