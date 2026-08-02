-- =============================================================================
-- 20260804000100_rent_generation_catchup.sql
--
-- Rent generation could only ever bill on the exact due day, and nothing on any
-- screen said when it had not run.
--
-- The old shape was:
--
--     v_due := (v_period_start + (least(r.due_day, v_days_in_month) - 1));
--     if v_due <> p_as_of then
--       continue;
--     end if;
--
-- so a lease with due_day = 5 was billed if and only if the job ran on the 5th.
-- Measured against this repo's own harness: running on the 6th, 7th and 30th
-- after missing the 5th produces ZERO rent rows, and never self-heals. One
-- Supabase maintenance window, one paused project, one pg_cron restart at the
-- wrong hour, and that month's rent is silently not owed by anybody. The
-- follow-up screen shows fewer people in arrears, which reads as good news.
--
-- Three changes here, and a fourth in the migration that follows.
--
-- 1. Generation catches up. It now bills every month in a bounded window whose
--    due date has arrived and which has not already been billed. Repeat runs
--    stay harmless because rent_dues_rent_uk already makes the insert idempotent
--    — that index is what has always made "run it again" safe, and this change
--    is really just letting the function use it.
--
-- 2. The window is bounded, and catch-up fills FORWARD from where billing
--    actually got to. A look-back of a few months heals a missed night,
--    including one that straddles a month end (due_day 30, missed, next run on
--    the 1st). It must not invent history, and there are two ways it could:
--
--    * Billing before the ledger began. The earliest month this will ever raise
--      is the agreement's own FIRST billed month. When a portfolio is loaded
--      into the system mid-tenancy — real start_date from 2024, opening arrears
--      entered as one period for June — that anchor is June, and the look-back
--      cannot reach behind it to raise March, April and May on top of a lump
--      that already accounts for them. An agreement with nothing billed yet is
--      anchored at its start month instead, which is what lets a missed night on
--      a brand-new tenancy still be caught the next morning.
--
--    * Billing an agreement whose start is unknown. A lease with no start_date
--      and no rent history has no anchor at all, so it keeps exactly the old
--      behaviour and is billed for the current month only. Those are rows loaded
--      before the column existed; nobody knows when the tenancy began, and
--      inventing arrears against a tenant is worse than the gap it would fill.
--
-- 3. There is a way back from a long outage, and service_role may take it.
--    Recovery used to require database-owner credentials in the SQL editor:
--    EXECUTE was revoked from authenticated AND service_role, so an owner
--    staring at a month of missing rent had no way to fix it from the
--    application. The grant is to service_role only — reached through a server
--    action behind requireOwnerAdmin(), the same path the staff screen already
--    uses for privileged work — so the PostgREST surface open to a signed-in
--    browser does not widen.
--
--    p_from is the escape hatch from the anchor rule in note 2. The anchor is
--    the right default precisely because it refuses to guess, but it also means
--    that once a catch-up has billed March the same call can never reach
--    February. Passing a month says "I know, start there anyway" — a deliberate
--    statement by a person, which is a different thing from a nightly job
--    inferring history. Only that explicit form ignores the anchor.
--
-- Charges are deliberately NOT raised for the whole window. 20260731000400
-- records a decision that back-dating a charge must not, as a side effect,
-- scatter lines across earlier months. So a catch-up month raises its charges
-- only when this run actually created that month's rent line — a genuine gap,
-- where the charges belong beside the rent — while the current month keeps
-- raising them either way, so a charge added mid-month still appears.
-- =============================================================================

-- The signature changes, so the old one has to go rather than sit alongside as
-- an overload: `generate_rent_dues('2026-06-05')` would then be ambiguous, and
-- the cron job body is exactly that call.
drop function if exists public.generate_rent_dues(date);
-- Defensive: makes the file safe to re-run against a database that already got
-- an earlier draft of it.
drop function if exists public.generate_rent_dues(date, int);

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
  -- 20260730000300_functions.sql); this check is defence in depth. pg_cron and
  -- the SQL editor carry no JWT claims and are unrestricted.
  if current_setting('request.jwt.claims', true) is not null
     or current_setting('request.jwt.claim.sub', true) is not null then
    if not public.is_owner_admin() then
      raise exception 'generate_rent_dues: not authorized' using errcode = '42501';
    end if;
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

comment on function public.generate_rent_dues(date, int, date) is
  'Nightly job (Spec Section 6). Raises rent and active recurring charges for every month in the look-back window whose due date has passed and which is not already billed, so a missed night heals itself. Idempotent via rent_dues_rent_uk. Never reaches behind an agreement''s first billed month unless p_from says otherwise, so loading a portfolio mid-tenancy cannot double-bill it.';

revoke all on function public.generate_rent_dues(date, int, date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.generate_rent_dues(date, int, date) from anon';
  end if;

  -- Still not reachable from a browser session.
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.generate_rent_dues(date, int, date) from authenticated';
  end if;

  -- Reachable from a server action behind requireOwnerAdmin(), so a missed
  -- night can be repaired without database-owner credentials.
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.generate_rent_dues(date, int, date) to service_role';
  end if;
end $$;


-- =============================================================================
-- Make a silent scheduler failure visible.
--
-- 20260730000500_cron.sql installs the jobs only if pg_cron is enabled, and
-- merely RAISE NOTICEs otherwise — `supabase db push` reports success either
-- way. That tolerance is deliberate and has to stay: the local harness and
-- `supabase db reset` have no pg_cron, and a migration that aborts there would
-- be a much worse bug than the one it guards. So the answer is not to make the
-- migration fail. It is to put the truth on a screen.
--
-- The number that actually matters is not "is a cron job scheduled" — it is
-- "how many live agreements should have been billed by now and were not". That
-- answer holds whether the job is missing, disabled, erroring, or scheduled and
-- quietly failing, and it is the only one of those an owner can act on.
-- =============================================================================
create or replace function public.rent_generation_health(p_as_of date default current_date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_month     date := date_trunc('month', p_as_of)::date;
  v_cron      boolean := false;
  v_jobs      text[] := '{}';
  v_unbilled  int;
  v_oldest    date;
begin
  -- Owner-only: this counts across the whole portfolio, which a manager is not
  -- entitled to, and it is only ever drawn on the owner's dashboard.
  if not public.is_owner_admin() then
    return null;
  end if;

  -- pg_cron may be absent (local harness), or present but with cron.job not
  -- readable by this owner. Neither is a reason to fail the dashboard, so both
  -- degrade to "unknown" rather than an error.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    begin
      execute $q$
        select coalesce(array_agg(jobname order by jobname), '{}'::text[])
        from cron.job
        where jobname in ('rent-dues-daily', 'expected-dates-resolve-daily')
          and active
      $q$ into v_jobs;
      v_cron := true;
    exception
      when others then
        v_cron := false;
    end;
  end if;

  -- Agreements whose rent for a month has come due and was never raised. The
  -- window matches what generation itself will heal, so a non-zero answer here
  -- means something a nightly run cannot fix on its own.
  select count(*), min(m.period_start)
    into v_unbilled, v_oldest
  from public.leases l
  cross join lateral (
    select gs::date as period_start
    from generate_series(v_month - interval '3 month', v_month, interval '1 month') gs
  ) m
  where l.status = 'active'
    and (m.period_start = v_month or l.start_date is not null)
    and (l.start_date is null
         or l.start_date <= (m.period_start + interval '1 month' - interval '1 day')::date)
    and (l.end_date is null or l.end_date >= m.period_start)
    and (m.period_start
         + (least(l.due_day,
                  extract(day from (m.period_start + interval '1 month' - interval '1 day'))::int) - 1)) <= p_as_of
    and not exists (
      select 1 from public.rent_dues rd
      where rd.lease_id = l.id
        and rd.period_start = m.period_start
        and rd.kind = 'rent'
    );

  return jsonb_build_object(
    'as_of',              p_as_of,
    'pg_cron_available',  v_cron,
    'scheduled_jobs',     to_jsonb(v_jobs),
    'generation_scheduled', ('rent-dues-daily' = any (v_jobs)),
    'unbilled_periods',   coalesce(v_unbilled, 0),
    'oldest_unbilled_month', v_oldest
  );
end;
$$;

comment on function public.rent_generation_health(date) is
  'Owner-only dashboard check: whether the nightly jobs are scheduled, and how many live agreements have a rent period that came due and was never raised. Returns null to anyone else.';

revoke all on function public.rent_generation_health(date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.rent_generation_health(date) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.rent_generation_health(date) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.rent_generation_health(date) to service_role';
  end if;
end $$;
