-- =============================================================================
-- 20260805000200_generation_guard_service_role.sql
--
-- "Raise it now" could never have worked.
--
-- The Home banner offers an owner a way to run rent generation by hand, for the
-- case a nightly run cannot heal on its own: a job that was never installed, or
-- one down for longer than the three-month catch-up window. Pressing it returned
--
--     Rent generation could not run. Please try again. (ref 00f1)
--
-- which is the reference for `generate_rent_dues: not authorized`.
--
-- The Server Action checks that the caller is the owner — reading the CALLER's
-- own profile through the CALLER's own session — and then calls the function
-- with the service key, because generation writes across the whole portfolio.
-- Supabase presents that key to Postgres as a JWT carrying `role: service_role`
-- and NO subject. So inside the function auth.uid() is null, is_owner_admin() is
-- false, and the guard rejected the one path built for manual recovery. The
-- nightly pg_cron job was unaffected: it carries no JWT at all, so the guard
-- never ran for it, which is why this stayed invisible.
--
-- The guard was asking the wrong question. "Does this call carry JWT claims"
-- is true of the service key as well as of a person, and the two want opposite
-- answers. What it meant to ask is "is a person with a session doing this", so
-- that is what it now asks.
--
-- Nothing here widens who may run generation. EXECUTE is still granted to
-- service_role alone and still revoked from public, anon and authenticated —
-- the grant is the control, as it always was, and `create or replace function`
-- leaves those privileges untouched. What changes is that the belt no longer
-- catches the person wearing the braces.
--
-- resolve_expected_payment_dates() carried a copy of the same guard. It is not
-- broken today, because only pg_cron calls it — but it would fail the same way
-- the first time anything called it with the service key, so it is fixed here
-- too rather than left as a trap.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Is this call a person with a session, rather than the scheduler or the server?
--
-- Three kinds of caller reach these functions, and only the first is a person:
--
--   authenticated / anon   PostgREST, on behalf of a browser. A JWT role claim,
--                          and for a signed-in user a subject as well.
--   service_role           PostgREST, on behalf of our own server code, which
--                          has already decided who is allowed. No subject.
--   pg_cron, SQL editor    No request context at all.
--
-- The role is read from the JWT claims first and from the session's role setting
-- second: PostgREST populated request.jwt.claim.role in older versions and only
-- request.jwt.claims in current ones, and it issues `set local role` either way.
-- The local test harness sets no claims and only `set role`, which the third
-- branch covers — so the tests exercise the same path a browser does.
--
-- Security invoker, deliberately: it reads the caller's own request context, and
-- there is nothing here for definer rights to reach.
-- -----------------------------------------------------------------------------
create or replace function public.request_is_end_user()
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select r.role is not null and r.role <> 'service_role'
  from (
    select coalesce(
             nullif(current_setting('request.jwt.claim.role', true), ''),
             nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
             nullif(current_setting('role', true), 'none')
           ) as role
  ) r;
$$;

comment on function public.request_is_end_user() is
  'True when the current call arrived through PostgREST on behalf of a person (anon or authenticated). False for the service key, for pg_cron and for a direct SQL session.';

-- Not part of the API. It is called from security-definer functions, which run
-- as the owner and need no grant of their own.
revoke all on function public.request_is_end_user() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.request_is_end_user() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.request_is_end_user() from authenticated';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- Both functions below are the existing bodies with the guard replaced, and
-- nothing else. `create or replace` keeps their grants and their comments.
-- -----------------------------------------------------------------------------

create or replace function public.generate_rent_dues(
  p_as_of           date default current_date,
  p_catch_up_months int  default 3,
  p_from            date default null
)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_this_month   date := date_trunc('month', p_as_of)::date;
  v_from_month   date := date_trunc('month', p_from)::date;
  v_window       int;
  v_earliest     date;
  v_period_start date;
  v_period_end   date;
  v_days         int;
  v_due          date;
  v_created      int := 0;
  v_new_rent     boolean;
  r              record;
  c              record;
  i              int;
begin
  -- Authorization here is the GRANT, not an if-statement (see the note in
  -- 20260730000300_functions.sql); this check is defence in depth. It applies to
  -- people with sessions, which is what request_is_end_user() means — pg_cron,
  -- the SQL editor and the service key are all outside it.
  if public.request_is_end_user() and not public.is_owner_admin() then
    raise exception 'generate_rent_dues: not authorized' using errcode = '42501';
  end if;

  -- How far back to look. An explicit p_from sets the window outright; the cap
  -- is a backstop against a typo turning into a decade-long loop, not a policy.
  if p_from is not null then
    v_window := least(
      greatest(
        (extract(year from age(v_this_month, v_from_month)) * 12
         + extract(month from age(v_this_month, v_from_month)))::int,
        0),
      240);
  else
    v_window := greatest(coalesce(p_catch_up_months, 0), 0);
  end if;

  for r in
    select l.id, l.rent_amount, l.due_day, l.start_date, l.end_date,
           -- The anchor: where this agreement's billing actually starts. First
           -- month already billed if there is one, otherwise the month the
           -- tenancy began, otherwise nothing — see note 2.
           coalesce(first_billed.period_start, date_trunc('month', l.start_date)::date) as anchor
    from public.leases l
    left join lateral (
      select min(rd.period_start) as period_start
      from public.rent_dues rd
      where rd.lease_id = l.id and rd.kind = 'rent'
    ) first_billed on true
    where l.status = 'active'
  loop
    -- Never behind the anchor, and never behind the look-back window. With no
    -- anchor at all, the current month is the only month. An explicit p_from is
    -- a person saying where to start, so it stands on its own.
    if p_from is not null then
      v_earliest := v_from_month;
    else
      v_earliest := greatest(
        (v_this_month - (v_window || ' month')::interval)::date,
        coalesce(r.anchor, v_this_month)
      );
    end if;

    -- Oldest month first, so a lease that has been missed for a while gets its
    -- periods in the order they were incurred.
    for i in reverse v_window .. 0 loop
      v_period_start := (v_this_month - (i || ' month')::interval)::date;

      if v_period_start < v_earliest then
        continue;
      end if;

      v_period_end := (v_period_start + interval '1 month' - interval '1 day')::date;
      v_days       := extract(day from v_period_end)::int;

      -- The agreement has to have been live during the month it is billed for.
      if (r.start_date is not null and r.start_date > v_period_end)
         or (r.end_date is not null and r.end_date < v_period_start) then
        continue;
      end if;

      v_due := (v_period_start + (least(r.due_day, v_days) - 1))::date;

      -- Not yet due. This is the only remaining reason to skip a month, and it
      -- is what stops the current month being billed early.
      if v_due > p_as_of then
        continue;
      end if;

      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
      values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, 'rent')
      on conflict (lease_id, period_start) where kind = 'rent' do nothing;

      v_new_rent := found;
      if v_new_rent then
        v_created := v_created + 1;
      end if;

      -- Current month: always, so a charge added mid-month still appears.
      -- Earlier month: only when this run filled a genuine gap.
      if i = 0 or v_new_rent then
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
      end if;
    end loop;
  end loop;

  return v_created;
end;
$$;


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
