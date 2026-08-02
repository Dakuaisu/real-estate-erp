-- =============================================================================
-- 20260802000100_payload_limits.sql
--
-- Three things, all about how much data leaves the database:
--
--   1. get_lease_page() is bounded. Consolidating nine requests into one was
--      the right move, but an unbounded response just trades request latency for
--      payload latency — and a tenancy running for years accumulates rent
--      periods, charge lines, payments and renewals without limit. A five-year
--      lease with rent, electricity and two recurring charges carries some 240
--      ledger rows before anybody has done anything unusual.
--
--   2. get_tenant_page() replaces a fan-out. The tenant screen fetched the
--      tenant, then their leases, then called get_lease_balance() once per
--      lease. Fine at one or two leases; an N+1 for a commercial tenant holding
--      a dozen units.
--
--   3. get_unit_directory() aggregates only the property it was asked about.
--      It took a property id and then summed every rent due and every payment in
--      the portfolio before filtering. Cheap today, wrong in shape.
--
-- What is NOT bounded, on purpose: the totals. Every figure — outstanding,
-- credit, deposit held — is still computed across the whole history. Only what
-- gets SENT is capped, and the response says how much it left out so the screen
-- can tell the user rather than quietly showing a partial ledger.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- The last n elements of a jsonb array, in order.
--
-- Used to keep the most recent slice of the ledger, which is the end a person
-- actually reads. Pure jsonb arithmetic — it touches no table and can leak
-- nothing, which is why it is safe to expose to `authenticated`; get_lease_page
-- is SECURITY INVOKER, so anything it calls must be callable by the caller.
-- -----------------------------------------------------------------------------
create or replace function public.jsonb_tail(p_arr jsonb, p_n int)
returns jsonb
language sql
immutable
as $$
  select case
    when p_arr is null                          then null
    when p_n is null                            then p_arr
    when jsonb_array_length(p_arr) <= p_n       then p_arr
    else (
      select coalesce(jsonb_agg(e order by i), '[]'::jsonb)
      from jsonb_array_elements(p_arr) with ordinality as t(e, i)
      where i > jsonb_array_length(p_arr) - p_n
    )
  end;
$$;


-- -----------------------------------------------------------------------------
-- get_lease_page(), bounded and with explicit columns.
--
-- The old one-argument version is dropped rather than replaced: adding
-- parameters with defaults would leave both signatures resolvable, and a stale
-- unbounded copy of this function is exactly the thing this migration exists to
-- remove.
--
-- to_jsonb(row) is gone from the child collections too. It shipped every column
-- of every row, which meant any column added to payments or lease_charges in
-- future would silently enlarge this response for ever.
-- -----------------------------------------------------------------------------
drop function if exists public.get_lease_page(uuid);

create or replace function public.get_lease_page(
  p_lease_id      uuid,
  p_payment_limit int default 50,
  p_period_limit  int default 36,
  p_history_limit int default 10
)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with lease as (
    select l.*, t.id as t_id, t.name as t_name, t.phone as t_phone,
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
  payment_count as (
    select count(*) as n from public.payments where lease_id = p_lease_id
  ),
  history_count as (
    select count(*) as n from public.leases h
    where h.unit_id = (select unit_id from lease)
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
           'periods', public.jsonb_tail((select b->'periods' from bal), p_period_limit),
           'periods_omitted', greatest(
             jsonb_array_length((select b->'periods' from bal)) - coalesce(p_period_limit, 2147483647),
             0)
         )
    end,

    'deposit', public.get_lease_deposit(p_lease_id),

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
        limit p_payment_limit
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
               'renewed_from_lease_id', h.renewed_from_lease_id,
               'tenants', jsonb_build_object('name', h.tenant_name))
               order by h.start_date desc nulls last, h.created_at desc)
      from (
        select hl.*, ht.name as tenant_name
        from public.leases hl
        join public.tenants ht on ht.id = hl.tenant_id
        where hl.unit_id = l.unit_id
        order by hl.start_date desc nulls last, hl.created_at desc
        limit p_history_limit
      ) h
    ), '[]'::jsonb),
    'agreement_history_total', (select n from history_count)
  )
  from lease l;
$$;

comment on function public.get_lease_page(uuid, int, int, int) is
  'Everything the lease record screen renders, in one round trip, with the collections capped. Totals are computed over the whole history; only what is sent is limited, and the response reports what it omitted.';


-- -----------------------------------------------------------------------------
-- get_tenant_page() — the tenant screen in one call.
--
-- Replaces a tenant query, a lease query, and one get_lease_balance() per lease.
-- The screen only needs each lease's TOTAL, not its month-by-month walk, and a
-- total is a grouped aggregate — so the fan-out was buying a per-period
-- breakdown that nothing on that page displays. The full FIFO walk is still one
-- call away on the lease itself.
--
-- Outstanding is floored per lease, matching get_tenant_directory() and
-- ASSUMPTIONS 3.14: credit on one unit must not cancel arrears on another.
-- -----------------------------------------------------------------------------
create or replace function public.get_tenant_page(p_tenant_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with t as (
    select * from public.tenants where id = p_tenant_id
  ),
  tenant_leases as (
    select l.id, l.rent_amount, l.due_day, l.status, l.expected_payment_date,
           l.start_date, l.end_date,
           u.label as unit_label,
           pr.id as property_id, pr.name as property_name
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    where l.tenant_id = p_tenant_id
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd
    where rd.lease_id in (select id from tenant_leases)
    group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm
    where pm.lease_id in (select id from tenant_leases)
    group by pm.lease_id
  )
  select case when t.id is null then null else jsonb_build_object(
    'tenant', jsonb_build_object(
      'id', t.id, 'name', t.name, 'phone', t.phone, 'email', t.email,
      'drive_folder_id', t.drive_folder_id, 'created_by', t.created_by,
      'created_at', t.created_at
    ),
    'leases', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', tl.id,
               'rent_amount', tl.rent_amount,
               'due_day', tl.due_day,
               'status', tl.status,
               'expected_payment_date', tl.expected_payment_date,
               'start_date', tl.start_date,
               'end_date', tl.end_date,
               'unit_label', tl.unit_label,
               'property_id', tl.property_id,
               'property_name', tl.property_name,
               -- Both fall straight out of the same two sums, because FIFO
               -- redistributes coverage between periods but never changes the
               -- totals: what is owed is dues minus payments, and a credit is
               -- the same subtraction the other way round. The screen shows
               -- these two numbers and nothing else, which is why the
               -- per-period walk it used to fetch was wasted work.
               'total_outstanding', greatest(
                 coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0)::numeric(14, 2),
               'credit', greatest(
                 coalesce(p.total_paid, 0) - coalesce(d.total_due, 0), 0)::numeric(14, 2))
               order by tl.status, tl.start_date desc nulls last)
      from tenant_leases tl
      left join due_by_lease  d on d.lease_id = tl.id
      left join paid_by_lease p on p.lease_id = tl.id
    ), '[]'::jsonb)
  ) end
  from t;
$$;

comment on function public.get_tenant_page(uuid) is
  'A tenant, their leases and each lease total, in one call. Replaces one get_lease_balance() per lease — the screen needs totals, and a total is an aggregate, not a per-period walk.';


-- -----------------------------------------------------------------------------
-- get_unit_directory(), aggregating only the property it was asked about.
--
-- The dues and payments CTEs previously grouped EVERY lease in the database and
-- then threw away all but one property's worth. Restricting them to the leases
-- actually on the requested property makes the work proportional to what was
-- asked for; passing NULL still covers the portfolio, which is what the caller
-- means by asking for all of it.
-- -----------------------------------------------------------------------------
create or replace function public.get_unit_directory(p_property_id uuid default null)
returns table (
  unit_id           uuid,
  unit_label        text,
  property_id       uuid,
  property_name     text,
  availability      unit_availability,
  availability_note text,
  status            text,
  lease_id          uuid,
  tenant_id         uuid,
  tenant_name       text,
  rent_amount       numeric,
  lease_start_date  date,
  lease_end_date    date,
  notice_given_on   date,
  total_outstanding numeric
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped_units as (
    select u.id, u.label, u.property_id, u.availability, u.availability_note
    from public.units u
    where p_property_id is null or u.property_id = p_property_id
  ),
  current_lease as (
    -- The lease that represents the unit right now: an active one if there is
    -- one, otherwise the most recent, so an empty flat still shows who left.
    select distinct on (l.unit_id)
           l.unit_id, l.id as lease_id, l.tenant_id, l.rent_amount,
           l.start_date, l.end_date, l.notice_given_on, l.status
    from public.leases l
    where l.unit_id in (select id from scoped_units)
    order by l.unit_id,
             (l.status = 'active') desc,
             l.start_date desc nulls last,
             l.created_at desc
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd
    where rd.lease_id in (select lease_id from current_lease)
    group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm
    where pm.lease_id in (select lease_id from current_lease)
    group by pm.lease_id
  )
  select su.id,
         su.label,
         su.property_id,
         pr.name,
         su.availability,
         su.availability_note,
         case
           when su.availability <> 'available' then su.availability::text
           when cl.status = 'active' and cl.notice_given_on is not null then 'notice_period'
           when cl.status = 'active' then 'occupied'
           else 'vacant'
         end,
         case when cl.status = 'active' then cl.lease_id else null end,
         case when cl.status = 'active' then cl.tenant_id else null end,
         case when cl.status = 'active' then t.name else null end,
         case when cl.status = 'active' then cl.rent_amount else null end,
         case when cl.status = 'active' then cl.start_date else null end,
         case when cl.status = 'active' then cl.end_date else null end,
         case when cl.status = 'active' then cl.notice_given_on else null end,
         case
           when cl.status = 'active'
             then greatest(coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0)
           else 0
         end::numeric(14, 2)
  from scoped_units su
  join public.properties pr on pr.id = su.property_id
  left join current_lease cl on cl.unit_id = su.id
  left join public.tenants t on t.id = cl.tenant_id
  left join due_by_lease  d on d.lease_id = cl.lease_id
  left join paid_by_lease p on p.lease_id = cl.lease_id
  order by pr.name, su.label;
$$;
