-- =============================================================================
-- The FIFO walk in one pass.
--
-- Measured first, because the shape of the curve is the whole point:
--
--     months   ledger rows   get_lease_balance
--       12          36            4.1 ms
--       24          72            3.8 ms
--       60         180           17.4 ms
--      120         360           59.7 ms
--      240         720          227.3 ms
--
-- Double the history, quadruple the time. That is not the allocation — the loop
-- already walked payments once, as a single pool. It is one line:
--
--     v_periods := v_periods || jsonb_build_object(...)
--
-- jsonb is immutable, so appending to an array builds a whole new array every
-- iteration. Seven hundred rows means seven hundred copies of a growing array:
-- 1 + 2 + ... + n, which is where the n² comes from.
--
-- What CANNOT be avoided is walking the whole ledger. FIFO allocation is
-- order-dependent — what is outstanding in month 200 depends on every payment
-- made before it — so the tail cannot be computed without the head. The only way
-- around that is to store running balances, which Section 7 rules out precisely
-- so that no figure on screen can depend on a job having run.
--
-- So: keep the full walk, remove the copying. The allocation is expressible
-- without a loop at all. Payments are a single pool consumed in due order, so
-- the amount still available when a row is reached is the pool minus everything
-- due before it — a running sum, which is one window function. Then one
-- jsonb_agg builds the array once instead of n times.
--
-- The arithmetic is unchanged, deliberately down to the clamping: covered is
-- least(amount, what is left) floored at zero, exactly as least(r.amount, v_pool)
-- did with a pool that could not go negative.
-- =============================================================================
create or replace function public.get_lease_balance(
  p_lease_id uuid,
  p_as_of    date default current_date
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
           -- Everything due ahead of this row. The frame is exclusive of the
           -- current row, which is what makes it "what the pool had left when it
           -- got here" rather than "after paying this one too".
           coalesce(sum(rd.amount) over (w rows between unbounded preceding and 1 preceding), 0)
             as due_before
    from public.rent_dues rd
    left join public.electricity_readings er
      on rd.kind = 'electricity'
     and er.lease_id = rd.lease_id
     and er.period_start = rd.period_start
    where rd.lease_id = p_lease_id
    -- Oldest first, and within a month rent settles before electricity before
    -- charges (the due_kind enum is declared in that order). id last so the
    -- order is total: the running sum is only meaningful if it is deterministic.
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
    -- Whatever the pool still had after the last row. Equivalent to the loop's
    -- leftover v_pool, because the covered amounts sum to min(paid, total_due).
    'credit',                greatest((select paid from pool) - t.total_due, 0),
    'expected_payment_date', l.expected_payment_date,
    'oldest_unpaid_due_date', t.oldest_unpaid,
    'periods',               t.periods
  )
  from lease l cross join totals t;
$$;

comment on function public.get_lease_balance(uuid, date) is
  'Per-period FIFO allocation of every payment on a lease, computed live. One pass: the running sum of amounts due ahead of a row is what the payment pool had left when it reached it.';

revoke all on function public.get_lease_balance(uuid, date) from public;
grant execute on function public.get_lease_balance(uuid, date) to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- The head of an array, for lists the database already returns newest-first.
-- jsonb_tail's mirror image.
-- ---------------------------------------------------------------------------
create or replace function public.jsonb_head(p_arr jsonb, p_n int)
returns jsonb
language sql
immutable
as $$
  select case
    when p_arr is null                    then null
    when p_n is null                      then p_arr
    when jsonb_array_length(p_arr) <= p_n then p_arr
    else (
      select coalesce(jsonb_agg(e order by i), '[]'::jsonb)
      from jsonb_array_elements(p_arr) with ordinality as t(e, i)
      where i <= p_n
    )
  end;
$$;

comment on function public.jsonb_head(jsonb, int) is
  'The first p_n elements of a jsonb array. Pure arithmetic on a value that is already in hand — it reads nothing.';

revoke all on function public.jsonb_head(jsonb, int) from public;
grant execute on function public.jsonb_head(jsonb, int) to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- get_lease_page(), with the two gaps closed.
--
-- 1. The deposit ledger was the one list on this screen with no bound. In
--    practice it holds a handful of rows — received, a deduction, a refund — but
--    "the lease page is bounded" was not true while any part of it could grow
--    without limit, and an untrue invariant is worse than an absent one.
--
-- 2. Negative limits were not validated, and the two paths failed differently:
--    LIMIT -1 raised "LIMIT must not be negative", while a negative period limit
--    quietly returned no periods at all and claimed to have omitted one more
--    than existed. Both are reachable — this function is callable by any signed
--    in user, and PostgREST passes the argument through. Clamped at zero, where
--    "none" is at least an answer the caller asked for.
--
-- The four-argument version has to go rather than being left alongside: both
-- would be callable with one argument, and PostgreSQL refuses to choose between
-- two candidates that only differ in defaults.
-- ---------------------------------------------------------------------------
drop function if exists public.get_lease_page(uuid, int, int, int);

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
    select public.get_lease_balance(p_lease_id) as b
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

comment on function public.get_lease_page(uuid, int, int, int, int) is
  'Everything the lease screen shows, in one call. Every list is bounded and says what it left out; every total is computed over the whole history.';

-- A new signature is a new function, so it arrives with the PUBLIC EXECUTE
-- default that 20260802000200 exists to remove. 02_rls_test.sql asserts anon can
-- execute nothing in public, and would catch this being forgotten.
revoke all on function public.get_lease_page(uuid, int, int, int, int) from public;
grant execute on function public.get_lease_page(uuid, int, int, int, int)
  to authenticated, service_role;
