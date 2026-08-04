-- =============================================================================
-- 20260808000100_hot_paths.sql
--
-- Four changes off the back of a performance audit, plus one index that was
-- always redundant. Nothing here changes what any query returns; each is a
-- cheaper way of getting the same answer, and each was measured before and after
-- against supabase/bench/scale.sql rather than reasoned about.
--
--   1. resolve_expected_payment_dates() built a full JSON balance document per
--      lease to read one scalar.        300 leases: 404 ms -> 79 ms
--   2. resolve_expected_date_on_payment() locked the lease row before finding
--      out there was nothing to do.     every payment insert, all day
--   3. generate_rent_dues() had no mutual exclusion, so "Raise it now" during
--      the nightly run waited on it row by row instead of saying so.
--   4. get_lease_page() asked for every rent period ever raised and then threw
--      all but 36 away.                 246-period lease: 5.3 ms -> 3.5 ms
--   5. electricity_readings_lease_idx duplicates the unique constraint index.
--
-- What is NOT here, and deliberately: the audit's headline recommendation was a
-- trigger-maintained lease_totals table to replace the two unbounded aggregates
-- in get_follow_up_today(). Measured, those two aggregates are 6.5 ms and 3.2 ms
-- of a 56 ms query — about a sixth of it, not the dominant term. The cost is
-- elsewhere, in the FIFO window over the periods of every lease that owes. A
-- totals table would buy ~9 ms today in exchange for derived state, which is the
-- one thing this schema has consistently refused. Revisit if the ledger triples
-- and the numbers say something different; do not do it on the strength of an
-- unmeasured claim.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The nightly job stops building a document to read a number.
-- -----------------------------------------------------------------------------
create or replace function public.resolve_expected_payment_dates(p_as_of date default current_date)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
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
    -- Two index-only sums, not a whole balance document.
    --
    -- get_lease_balance() walks the lease's entire rent history with a window
    -- function, allocates every payment against every period, and builds a JSON
    -- array of the lot — all of which is discarded here except this one number.
    -- The sibling trigger resolve_expected_date_on_payment() has always done it
    -- this way; 20260804000500 argues why the two agree, and both sums are
    -- index-only scans on rent_dues_lease_amount_idx and payments_lease_amount_idx.
    --
    -- Measured on the bench portfolio, 300 leases with a lapsed date:
    -- 404 ms before, 79 ms after.
    --
    -- greatest(..., 0) is not decoration. total_outstanding is a sum of per-period
    -- outstanding amounts, each of them clamped at zero by the FIFO allocation,
    -- so an OVERPAID lease reports 0 and not a negative number — and this figure
    -- is written to expected_payment_history.balance_at_time, which is
    -- append-only. Without the clamp every overpaid tenancy would record a
    -- negative balance where it used to record zero. The outcome is unaffected
    -- either way (both are <= 0, both are 'kept'), which is exactly what makes
    -- it the kind of difference that would have shipped unnoticed.
    select greatest(
             coalesce((select sum(rd.amount) from public.rent_dues rd
                        where rd.lease_id = r.id), 0)
           - coalesce((select sum(pm.amount) from public.payments pm
                        where pm.lease_id = r.id), 0),
             0)
      into v_outstanding;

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


-- -----------------------------------------------------------------------------
-- 2. The payment trigger stops locking the lease when there is nothing to do.
-- -----------------------------------------------------------------------------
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
  -- Look first, lock second.
  --
  -- This fires on every payment insert — the most frequent write in the system —
  -- and in the ordinary case there is no expected date to resolve and nothing to
  -- do. Taking the row lock before finding that out held an exclusive lock on
  -- the lease until the transaction committed, against renew_lease() and against
  -- the nightly clearing update, in exchange for no work at all.
  --
  -- The unlocked read can be stale in one direction only: somebody may set an
  -- expected date between this read and the commit. That is the same race the
  -- locked version had against a date set after ITS read, and it resolves the
  -- same way — on the next payment, or overnight.
  select l.id, l.tenant_id, l.expected_payment_date
    into v_lease
  from public.leases l
  where l.id = new.lease_id;

  if not found or v_lease.expected_payment_date is null then
    return null;
  end if;

  -- There is work, so now take the lock and read again. A second payment
  -- settling the same balance waits here and then finds expected_payment_date
  -- already cleared, which is what the lock was always for. Note that it is not
  -- what makes this correct: expected_payment_history_lease_date_uk and the
  -- ON CONFLICT DO NOTHING below are, as the note at the top of this migration
  -- argues.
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


-- -----------------------------------------------------------------------------
-- 3. Rent generation refuses to run twice at once.
--
-- The message matters as much as the lock: friendlyDbError() maps it, so an
-- owner who presses "Raise it now" at one in the morning is told the nightly run
-- is already doing it rather than watching a spinner or, worse, being told
-- nothing was left to raise.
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


-- -----------------------------------------------------------------------------
-- 4. The lease page asks for the tail instead of trimming the whole ledger.
-- -----------------------------------------------------------------------------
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
    -- Ask for the tail, rather than asking for everything and throwing most of
    -- it away. This used to pass NULL — build the whole array — and then trim it
    -- here with jsonb_tail, which on a long tenancy means aggregating every
    -- period into JSON, unnesting the lot with ORDINALITY, filtering and
    -- re-aggregating, to send 36. get_lease_balance already takes the limit and
    -- already returns periods_omitted computed from the true count, which is the
    -- only thing the full array was needed for.
    --
    -- Measured on a 246-period lease: 5.3 ms of balance work becomes 3.5 ms.
    select public.get_lease_balance(p_lease_id, current_date,
                                    (select periods from bounds)) as b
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
    -- Already capped, already counted: periods_omitted comes back as
    -- greatest(period_count - limit, 0), which is exactly what was recomputed
    -- here from the length of the full array.
    'balance', (select b from bal),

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


-- -----------------------------------------------------------------------------
-- 5. One index that never did anything the unique constraint was not already
--    doing.
--
--    electricity_readings_lease_period_uk is unique (lease_id, period_start);
--    this index was (lease_id, period_start DESC). A btree scans backwards just
--    as well as forwards, so DESC ordering never needed its own index. The two
--    were created three lines apart in 20260730000800 and both have been
--    maintained on every reading written since.
--
--    Dropped rather than left alone because electricity_readings is written by
--    the meter-reading flow on a schedule and every index costs that write.
-- -----------------------------------------------------------------------------
drop index if exists public.electricity_readings_lease_idx;
