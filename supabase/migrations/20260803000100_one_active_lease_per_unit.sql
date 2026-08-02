-- =============================================================================
-- One active agreement per unit, enforced by the database.
--
-- Until now nothing stopped a second active lease being created on a unit that
-- already had one. It was not a theoretical hole: the new-lease form lists every
-- unit the caller can see, with no occupancy filter, so two clicks put a second
-- tenant on an occupied flat. The consequences were quiet rather than loud —
-- get_unit_directory picks one of the two and simply does not mention the other,
-- and generate_rent_dues bills both, so the unit shows one tenant on screen
-- while quietly accruing rent against two.
--
-- The whole schema already assumes this rule. The unit's status is derived from
-- "the" active lease; the directory joins to one row; the follow-up list treats
-- an agreement as a tenancy. Writing the assumption down as a constraint is
-- cheaper than teaching four read paths to cope with a state that should not
-- exist.
--
-- Partial, because only ACTIVE agreements are exclusive. Ended ones accumulate
-- on a unit forever, and that accumulation is the agreement history.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Refuse to proceed on data that already breaks the rule, and say exactly what
-- breaks it. Picking one lease to end automatically would be the database
-- choosing which tenancy is real — that is a decision for whoever knows the
-- building.
-- ---------------------------------------------------------------------------
do $$
declare
  v_bad text;
begin
  select string_agg(format('%s (%s active agreements)', u.label, c.n), ', ' order by u.label)
    into v_bad
  from (
    select unit_id, count(*) as n
    from public.leases
    where status = 'active'
    group by unit_id
    having count(*) > 1
  ) c
  join public.units u on u.id = c.unit_id;

  if v_bad is not null then
    raise exception
      'Cannot enforce one active agreement per unit: % already has more than one. End the agreements that are no longer live, then re-run this migration.',
      v_bad;
  end if;
end;
$$;

create unique index if not exists leases_one_active_per_unit
  on public.leases (unit_id)
  where status = 'active';

comment on index public.leases_one_active_per_unit is
  'A unit has at most one active agreement. Ended agreements are unconstrained — they are the history.';

-- ---------------------------------------------------------------------------
-- renew_lease(), reordered and given early-termination semantics.
--
-- TWO changes, and the first one is forced by the index above.
--
-- 1. The old agreement is closed BEFORE the new one is inserted. A partial
--    unique index cannot be deferred to end-of-transaction — only a UNIQUE
--    constraint can be DEFERRABLE, and a constraint cannot be partial — so the
--    unit has to be free at the instant the insert runs. The two writes are
--    still in one transaction, so nothing outside ever sees the gap.
--
-- 2. The guard against renewing twice moved into that UPDATE's WHERE clause.
--    The old shape read the row, checked renewal_status in plpgsql, and acted on
--    what it had read. Under READ COMMITTED two concurrent renewals of the same
--    agreement both read 'not_started' and both proceed: the first UPDATE takes
--    the row lock, the second waits, and then applies anyway because its
--    decision was made before it waited. Putting the condition in the WHERE
--    makes Postgres re-evaluate it after the lock is granted, so the second
--    transaction matches no rows and gets told the truth. The early check is
--    kept purely so the common case gets the friendly message without doing any
--    work.
--
-- The end date now follows the user's rule for renewing early: if the new term
-- starts before the old one was due to finish, the old agreement is recorded as
-- having ended the day before, and why, rather than being left with an end date
-- that overlaps its successor. least() covers all three cases in one expression
-- — it ignores NULL, so an open-ended agreement gets the day before; a normal
-- renewal starting after the term keeps the agreed end date; and only an early
-- start pulls it in.
--
-- Because moving that date destroys the originally agreed one, the reason text
-- names it. That is the only place it survives, so it is appended to any reason
-- already recorded rather than replacing it.
-- ---------------------------------------------------------------------------
create or replace function public.renew_lease(
  p_lease_id     uuid,
  p_start_date   date,
  p_end_date     date    default null,
  p_rent_amount  numeric default null,
  p_due_day      int     default null,
  p_copy_charges boolean default true,
  p_copy_parties boolean default true
)
returns uuid
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  old_lease public.leases%rowtype;
  v_new_id  uuid;
  v_month   date := date_trunc('month', p_start_date)::date;
  v_closed  date := p_start_date - 1;
  v_early   boolean;
begin
  -- RLS-filtered: an invisible lease behaves exactly like a missing one.
  select * into old_lease from public.leases where id = p_lease_id;
  if not found then
    raise exception 'That agreement does not exist, or is not one of yours'
      using errcode = '42501';
  end if;

  if old_lease.renewal_status = 'renewed' then
    raise exception 'This agreement has already been renewed'
      using errcode = '23505';
  end if;

  v_early := old_lease.end_date is not null and v_closed < old_lease.end_date;

  update public.leases
     set status         = 'ended',
         renewal_status = 'renewed',
         renewal_date   = p_start_date,
         -- The old agreement stops the day before the new one starts, unless it
         -- had already agreed to finish earlier than that.
         end_date       = least(end_date, v_closed),
         termination_reason = case
           when not v_early then termination_reason
           else trim(
             coalesce(termination_reason || ' ', '') ||
             format(
               'Ended early on %s because a replacement agreement starts %s. The agreed term ran to %s.',
               to_char(v_closed, 'DD Mon YYYY'),
               to_char(p_start_date, 'DD Mon YYYY'),
               to_char(old_lease.end_date, 'DD Mon YYYY')
             )
           )
         end
   where id = old_lease.id
     -- Re-checked after the row lock is granted, which is what makes two
     -- simultaneous renewals mutually exclusive rather than merely unlikely.
     and renewal_status is distinct from 'renewed';

  if not found then
    raise exception 'This agreement has already been renewed'
      using errcode = '23505';
  end if;

  insert into public.leases (
    unit_id, tenant_id, rent_amount, due_day, escalation_terms, deposit,
    electricity_rate, status, start_date, end_date, possession_date, handover_date,
    notice_period_days, lock_in_months, registration_status, stamp_duty_paid_by,
    utilities_paid_by, parking_slots, renewed_from_lease_id, renewal_status
  )
  values (
    old_lease.unit_id, old_lease.tenant_id,
    coalesce(p_rent_amount, old_lease.rent_amount),
    coalesce(p_due_day, old_lease.due_day),
    old_lease.escalation_terms, old_lease.deposit,
    old_lease.electricity_rate, 'active', p_start_date, p_end_date,
    old_lease.possession_date, old_lease.handover_date,
    old_lease.notice_period_days, old_lease.lock_in_months,
    -- A renewal is a fresh agreement, so its registration starts over rather
    -- than inheriting the old one's number and date.
    case when old_lease.registration_status = 'not_required'
         then 'not_required'::registration_status
         else 'pending'::registration_status end,
    old_lease.stamp_duty_paid_by, old_lease.utilities_paid_by,
    old_lease.parking_slots, old_lease.id, 'not_started'
  )
  returning id into v_new_id;

  if p_copy_charges then
    insert into public.lease_charges
      (lease_id, name, category, amount, start_month, end_month, active, note, created_by)
    select v_new_id, lc.name, lc.category, lc.amount, v_month, null, true, lc.note, auth.uid()
    from public.lease_charges lc
    where lc.lease_id = old_lease.id and lc.active;
  end if;

  if p_copy_parties then
    insert into public.lease_parties
      (lease_id, role, name, phone, email, id_proof_type, id_proof_number, note, created_by)
    select v_new_id, lp.role, lp.name, lp.phone, lp.email,
           lp.id_proof_type, lp.id_proof_number, lp.note, auth.uid()
    from public.lease_parties lp
    where lp.lease_id = old_lease.id;
  end if;

  return v_new_id;
end;
$$;

comment on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) is
  'Creates the replacement agreement, optionally copying charges and parties, and closes the old one — in one transaction. Rent periods, payments and deposits stay with the agreement they arose under. Renewing before the old term ends records it as an early termination.';

-- CREATE OR REPLACE keeps the existing ACL, but the invariant in 02_rls_test.sql
-- is worth restating rather than inheriting: nothing in public is executable by
-- PUBLIC (and so by anon), and this function is reachable by signed-in staff.
revoke all on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) from public;
grant execute on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean)
  to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- The agreement history now carries the termination reason, so the panel can
-- show why a term stopped short instead of just showing a date that no longer
-- matches the agreement anyone signed.
-- ---------------------------------------------------------------------------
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
    select l.*,
           t.id as t_id, t.name as t_name, t.phone as t_phone,
           u.id as u_id, u.label as u_label,
           pr.id as pr_id, pr.name as pr_name
    from public.leases l
    left join public.tenants t    on t.id = l.tenant_id
    left join public.units u      on u.id = l.unit_id
    left join public.properties pr on pr.id = u.property_id
    where l.id = p_lease_id
  ),
  bal as (
    select public.get_lease_balance(p_lease_id) as b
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
        limit p_history_limit
      ) h
    ), '[]'::jsonb),
    'agreement_history_total', (select n from history_count)
  )
  from lease l;
$$;

comment on function public.get_lease_page(uuid, int, int, int) is
  'Everything the lease screen shows, in one call. Lists are bounded; every total is computed over the whole history.';

revoke all on function public.get_lease_page(uuid, int, int, int) from public;
grant execute on function public.get_lease_page(uuid, int, int, int)
  to authenticated, service_role;
