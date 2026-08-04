-- =============================================================================
-- 20260808000400_audit_fixes.sql
--
-- Six findings from the 8 August bug audit, all reproduced against this schema
-- before anything was changed.
--
--   BUG-001  S1  Renewing mid-month billed the renewal month TWICE — a full
--                rent on the outgoing agreement and another on the incoming one,
--                the second due before it started. One continuous tenancy,
--                charged twice for one month.
--   BUG-002  S2  A property manager could rewrite renewed_from_lease_id and make
--                a lease report an unrelated lease's deposit as held.
--   BUG-003  S2  A meter reading whose period_start was not the 1st was billed to
--                the tenant and invisible on the collection sheet.
--   BUG-004  S2  The owner's "rent not raised" banner counted months generation
--                refuses to raise, so it could never be cleared.
--   BUG-009  S3  A mid-month start was billed a full month due BEFORE the
--                tenancy began.
--
-- Two of these needed a decision, and this file makes the narrow one and leaves
-- the wide one alone. It does NOT introduce proration — nothing in this system
-- prorates, on either side of a mid-period change, and making rent generation
-- the first place that does would be a product change wearing a bug fix's
-- clothes. What it does is stop the same month being billed twice, and stop a
-- due date falling before the tenancy it belongs to.
--
-- Still open, deliberately, and both flagged rather than guessed:
--   * whether a mid-month renewal or a mid-month start should prorate;
--   * whether the final partly-occupied month of a lease ended before its due
--     day is owed (BUG-006 — generation is active-leases-only by design, and
--     nothing bills that month today).
-- =============================================================================


-- -----------------------------------------------------------------------------
-- The earliest month a lease may be billed for, in one place.
--
-- Rent generation and the health banner both need this answer and they used to
-- compute it separately — generation with an anchor, the banner with none. That
-- disagreement WAS BUG-004: the banner counted months generation would never
-- create, so it showed a number the owner could not act on and which no button
-- would clear.
--
-- Three rules, in order of precedence:
--
--   1. Never behind the lease's own first billed month. This is the existing
--      "don't invent history" rule (ASSUMPTIONS 5.21) that stops a portfolio
--      imported mid-tenancy being handed twelve months of fabricated debt.
--   2. Otherwise, the month the tenancy began.
--   3. And never earlier than the month AFTER the agreement it renewed was last
--      billed for. This is the BUG-001 fix. renew_lease pulls the outgoing
--      agreement's end date back to the day before the renewal, but it does not
--      unbill the month it has already raised — so without this the incoming
--      agreement bills that month again, at the new rent, due on a day before it
--      existed. A renewal is one continuous tenancy; a month belongs to whichever
--      agreement already billed it.
--
-- greatest() ignores NULLs in Postgres, so a lease with no predecessor and no
-- billed history still falls through to its start month.
--
-- One generation back is enough: each renewal's own anchor was bounded the same
-- way when it was billed, so the chain is already monotonic.
-- -----------------------------------------------------------------------------
create or replace function public.lease_billing_anchor(
  p_lease_id     uuid,
  p_start_date   date,
  p_renewed_from uuid
)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  select greatest(
           coalesce(
             (select min(rd.period_start)
                from public.rent_dues rd
               where rd.lease_id = p_lease_id and rd.kind = 'rent'),
             date_trunc('month', p_start_date)::date
           ),
           (select (max(rd.period_start) + interval '1 month')::date
              from public.rent_dues rd
             where rd.lease_id = p_renewed_from and rd.kind = 'rent')
         );
$$;

comment on function public.lease_billing_anchor(uuid, date, uuid) is
  'The earliest month a lease may be billed for: never behind its own first billed month, never behind the month it started, and never earlier than the month after the agreement it renewed was last billed. Shared by generate_rent_dues and rent_generation_health so the two cannot disagree.';

-- Not API surface. Called from security-definer functions, which run as the
-- owner and need no grant of their own.
revoke all on function public.lease_billing_anchor(uuid, date, uuid) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.lease_billing_anchor(uuid, date, uuid) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.lease_billing_anchor(uuid, date, uuid) from authenticated';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- BUG-001 and BUG-009: generation uses the shared anchor, and no period falls
-- due before its tenancy.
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

  -- One run at a time.
  --
  -- The nightly job and the "Raise it now" button do the same work, and running
  -- both at once is not a correctness problem: every insert is ON CONFLICT DO
  -- NOTHING and rent_dues_rent_uk decides the winner. What it is, is slow. The
  -- second run blocks row by row on the first one's uncommitted inserts and can
  -- sit there for as long as the whole nightly pass takes, with an owner
  -- watching a spinner and nothing on screen to say why.
  --
  -- Transaction-scoped, so it is released on commit or rollback and there is
  -- nothing to clean up if the session dies. try, not wait: the honest answer
  -- here is "already running", not a queue.
  if not pg_try_advisory_xact_lock(hashtext('public.generate_rent_dues')) then
    raise exception 'generate_rent_dues: a run is already in progress'
      using errcode = '55P03';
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
           public.lease_billing_anchor(l.id, l.start_date, l.renewed_from_lease_id) as anchor
    from public.leases l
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

      /*
       * A rent period cannot fall due before the tenancy existed.
       *
       * A lease starting on the 20th with a due day of the 1st was being billed
       * a full month due on the 1st — nineteen days before it began — so the
       * tenant appeared in arrears, on the day the agreement was created, for a
       * period during which they did not live there.
       *
       * Clamped to the start date rather than skipped. Skipping the month would
       * have been the other obvious reading, and it silently gives away the days
       * the tenant DID occupy — the same class of quiet revenue loss as a final
       * month never billed. This keeps the month owed and makes the date honest.
       *
       * Whether that first month should be PRORATED is still open and is not
       * decided here: nothing in this system prorates anything, on either side of
       * a mid-period change, and making rent generation the first place that does
       * would be a product decision dressed as a bug fix.
       */
      if r.start_date is not null and v_due < r.start_date then
        v_due := r.start_date;
      end if;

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


-- -----------------------------------------------------------------------------
-- BUG-004: the banner counts only what generation would actually raise.
-- -----------------------------------------------------------------------------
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
  cross join lateral (
    select public.lease_billing_anchor(l.id, l.start_date, l.renewed_from_lease_id) as anchor
  ) a
  where l.status = 'active'
    /*
     * The same floor generation uses, which is the whole point of this change.
     *
     * This count had no anchor at all: it counted any month in the window whose
     * due date had passed and which had no rent row, for any lease with a
     * start_date. For a portfolio loaded mid-tenancy — a real start date years
     * back, with opening arrears entered as one recent period, which is the
     * go-live flow the README documents — that counted months generation
     * deliberately refuses to invent. The banner read "1 agreement", pressing
     * "Raise it now" created nothing, and the count never moved.
     *
     * That is worse than a wrong number. This banner is the only signal an owner
     * has that rent silently is not being raised, and one that cannot be cleared
     * teaches them to ignore it — which is exactly what would hide a real
     * unbilled month later.
     */
    and m.period_start >= a.anchor
    and (m.period_start = v_month or l.start_date is not null)
    and (l.start_date is null
         or l.start_date <= (m.period_start + interval '1 month' - interval '1 day')::date)
    and (l.end_date is null or l.end_date >= m.period_start)
    -- Clamped to the start date exactly as generation clamps it, so the two
    -- cannot disagree about whether a first partial month has come due.
    and greatest(
          (m.period_start
           + (least(l.due_day,
                    extract(day from (m.period_start + interval '1 month' - interval '1 day'))::int) - 1))::date,
          l.start_date
        ) <= p_as_of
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


-- -----------------------------------------------------------------------------
-- BUG-002: renewal lineage is not a term a manager may edit.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_lease_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app_role := public.current_app_role();
begin
  -- No JWT: pg_cron and SECURITY DEFINER database jobs are unrestricted.
  if auth.uid() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    return new;
  end if;

  if v_role = 'property_manager' then
    if new.id is distinct from old.id
       or new.created_at is distinct from old.created_at
    then
      raise exception 'A lease record cannot be re-identified'
        using errcode = '42501';
    end if;

    if new.unit_id is distinct from old.unit_id
       or new.tenant_id is distinct from old.tenant_id
    then
      raise exception
        'A lease cannot be moved to a different unit or tenant. End this lease and create a new one instead'
        using errcode = '42501';
    end if;

    /*
     * Renewal lineage, locked for the same reason and with its own message.
     *
     * renewed_from_lease_id is structural history that only renew_lease() is
     * meant to write, and it was the one column of that kind this trigger did not
     * cover. A manager could point any lease they can edit at any other lease
     * they can see — and since 20260804000200 made get_lease_deposit walk the
     * renewal chain, doing so makes a lease with an empty deposit ledger report
     * the other lease's deposit as currently held. Reproduced: lease with held=0
     * reporting held=80,000 carried_forward=80,000 belonging to an unrelated
     * agreement, which distorts refund arithmetic and the deposit status staff
     * act on.
     *
     * Bounded to leases the manager can already read — deposit_entries RLS still
     * filters the summed rows, so this was never a cross-property leak — but it
     * is data corruption reachable over PostgREST with an ordinary staff login,
     * and it forges a renewal link that the agreement-history panel and unit
     * history then present as fact.
     */
    if new.renewed_from_lease_id is distinct from old.renewed_from_lease_id then
      raise exception
        'Renewal history cannot be edited. Use Renew on the agreement it follows'
        using errcode = '42501';
    end if;

    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;


-- -----------------------------------------------------------------------------
-- BUG-003: a meter reading belongs to a whole month.
--
-- electricity_readings.period_start had no alignment constraint, so a reading
-- could be inserted for the 15th. sync_electricity_due() copies that date
-- straight into rent_dues, and the collection sheet and the tenant statement
-- both bucket by date_trunc('month', period_start) — so the charge counted
-- towards what the tenant owed and appeared in none of the month's itemised
-- columns. Reproduced: a 2,000 electricity due for 15 July, with the July sheet
-- showing electricity = null, month_total = 0 and total_due = 2,000. "The sheet
-- doesn't add up to what he owes," with nothing on it to explain the gap.
--
-- The reading form always sends the 1st, so this was never reachable through the
-- UI — but a property manager holds a direct INSERT grant on this table, which
-- is exactly the threat model rent_dues_charge_month_chk was added for in
-- 20260804000500. That fix guarded one-off charges and left the electricity path
-- open; this closes the asymmetry.
--
-- period_end is checked too, because a reading covers a month and a period that
-- ends anywhere but that month's last day means the same thing went wrong.
-- -----------------------------------------------------------------------------
do $$
declare
  v_bad int;
begin
  select count(*) into v_bad
  from public.electricity_readings
  where period_start <> date_trunc('month', period_start)::date
     or period_end <> (date_trunc('month', period_start) + interval '1 month' - interval '1 day')::date;

  if v_bad > 0 then
    raise notice
      'electricity_readings_month_chk is being added NOT VALID: % existing reading(s) are not aligned to a whole month. Normalise them, then run: alter table public.electricity_readings validate constraint electricity_readings_month_chk;',
      v_bad;
  end if;
end $$;

alter table public.electricity_readings
  drop constraint if exists electricity_readings_month_chk;

-- NOT VALID, which the notice above already promises and this did not deliver.
--
-- Without it the ADD CONSTRAINT validates every existing row, so on exactly the
-- dirty data the check anticipates — an ordinary mid-month meter cycle in
-- imported records — this migration fails, and 000500 through 000700 never
-- apply. That is the cross-tenant lease fix, the attribution pinning, the IST
-- sweep and the service-role guard, all silently absent behind one failed
-- statement. NOT VALID enforces the rule on every new and updated row from now
-- on and leaves history alone until somebody validates it deliberately.
alter table public.electricity_readings
  add constraint electricity_readings_month_chk
  check (
    period_start = date_trunc('month', period_start)::date
    and period_end = (date_trunc('month', period_start) + interval '1 month' - interval '1 day')::date
  ) not valid;
