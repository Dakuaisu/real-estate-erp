-- =============================================================================
-- 20260822000900_follow_up_due_split.sql
--
-- The follow-up list learns to split what is owed into THIS MONTH and BEFORE.
--
--   current_month_due  numeric   charges raised for the month being chased
--   arrears_due        numeric   everything still owed from earlier months
--
-- WHY. The reminder message quotes one figure — "the amount currently due for
-- electricity and charges is Rs 11,912.02" — and a tenant who has been paying
-- every month cannot tell that from a tenant who has not. The two are a very
-- different conversation, and the office was having to open the agreement to
-- find out which one they were in. Naming both in the message answers it before
-- anybody asks: "Rs 2,340.00 for this month and Rs 9,572.02 from before."
--
-- THE TWO ALWAYS SUM TO total_outstanding, and that is a property worth
-- protecting rather than a coincidence. The split is `period_start < this month`
-- against `period_start >= this month`, so there is no third bucket a rupee can
-- fall into — a due dated next month (a charge raised early) lands in
-- current_month_due rather than vanishing from the arithmetic. A message whose
-- parts do not add up to its total is worse than one that never broke it down.
--
-- HOW THE PER-DUE FIGURE IS DERIVED. FIFO, from the window the function already
-- computes. `cumulative` runs a running total over each lease's dues in the
-- settlement order, so for any one due:
--
--     outstanding = greatest(0, least(amount, running_total - total_paid))
--
-- which is the amount of that due not reached by the money paid so far. That is
-- the same rule settled_dues_for_leases applies, computed here from a window
-- this function was already building rather than by calling it — the follow-up
-- list is the home screen's query and does not need a second pass over the dues.
--
-- RESTATED, not patched, and the IST default below is the reason this file has
-- to be read carefully. 20260822000750 patched `default current_date` onto
-- (now() at time zone 'Asia/Kolkata')::date on the DEPLOYED function, because
-- three earlier migrations had each restated this function from a source file
-- that still said current_date and silently put the UTC calendar day back. This
-- definition carries the IST default, so restating it is safe. Anything that
-- restates it after this must carry it too, or the follow-up list computes
-- against yesterday between midnight and 05:30 IST — which is exactly when the
-- nightly jobs run.
-- =============================================================================

drop function if exists public.get_follow_up_today(date);

create or replace function public.get_follow_up_today(
  p_as_of date default (now() at time zone 'Asia/Kolkata')::date
)
returns table (
  lease_id                 uuid,
  tenant_id                uuid,
  tenant_name              text,
  tenant_phone             text,
  property_id              uuid,
  property_name            text,
  unit_label               text,
  unpaid_rent_months       date[],
  total_outstanding        numeric,
  current_month_due        numeric,
  arrears_due              numeric,
  expected_payment_date    date,
  oldest_unpaid_due_date   date,
  urgency_date             date,
  days_late                integer,
  lease_status             lease_status,
  reason                   text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped as (
    select l.id            as lease_id,
           l.tenant_id     as tenant_id,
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
  -- `due_date <= p_as_of`: generation raises a month when its due date arrives,
  -- so a reminder for a month not yet due is not an arrear and must not put
  -- anybody on the list.
  rent_unpaid as (
    select rp.lease_id,
           array_agg(rp.period_start order by rp.period_start) as months,
           min(rp.due_date)                                    as oldest_due
    from public.rent_periods rp
    where rp.settled_at is null
      and rp.due_date <= p_as_of
    group by rp.lease_id
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd
    group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm
    group by pm.lease_id
  ),
  totals as (
    select s.lease_id,
           coalesce(d.total_due, 0)  as total_due,
           coalesce(p.total_paid, 0) as total_paid
    from scoped s
    left join due_by_lease  d on d.lease_id = s.lease_id
    left join paid_by_lease p on p.lease_id = s.lease_id
  ),
  owing as (
    select lease_id, total_paid
    from totals
    where total_due - total_paid > 0
  ),
  cumulative as (
    select rd.lease_id,
           rd.due_date,
           rd.period_start,
           rd.amount,
           sum(rd.amount) over (
             partition by rd.lease_id
             order by rd.due_date, rd.period_start, rd.kind, coalesce(rd.label, ''), rd.id
             rows between unbounded preceding and current row
           ) as cum_amount
    from public.rent_dues rd
    where rd.lease_id in (select lease_id from owing)
  ),
  first_uncovered as (
    select c.lease_id,
           min(c.due_date) as oldest_unpaid_due_date
    from cumulative c
    join owing o on o.lease_id = c.lease_id
    where c.cum_amount > o.total_paid
    group by c.lease_id
  ),
  -- The same running total, read a second way: how much of each individual due
  -- the payments have not reached. Bucketed by month against p_as_of, so the two
  -- figures partition the balance rather than sampling it.
  split as (
    select c.lease_id,
           sum(
             case when c.period_start >= date_trunc('month', p_as_of)::date
                  then greatest(0, least(c.amount, c.cum_amount - o.total_paid))
                  else 0 end
           )::numeric(14, 2) as current_month_due,
           sum(
             case when c.period_start < date_trunc('month', p_as_of)::date
                  then greatest(0, least(c.amount, c.cum_amount - o.total_paid))
                  else 0 end
           )::numeric(14, 2) as arrears_due
    from cumulative c
    join owing o on o.lease_id = c.lease_id
    group by c.lease_id
  ),
  -- least() ignores NULLs in Postgres, so a lease behind only on rent takes the
  -- rent date and one behind only on electricity takes the due date.
  ranked as (
    select s.lease_id,
           s.tenant_id,
           s.tenant_name,
           s.tenant_phone,
           s.property_id,
           s.property_name,
           s.unit_label,
           s.expected_payment_date,
           s.lease_status,
           coalesce(ru.months, '{}'::date[])                         as unpaid_rent_months,
           coalesce(array_length(ru.months, 1), 0)                   as unpaid_count,
           greatest(tt.total_due - tt.total_paid, 0)::numeric(14, 2) as outstanding,
           coalesce(sp.current_month_due, 0)::numeric(14, 2)         as current_month_due,
           coalesce(sp.arrears_due, 0)::numeric(14, 2)               as arrears_due,
           least(fu.oldest_unpaid_due_date, ru.oldest_due)           as oldest_unpaid
    from scoped s
    join totals tt               on tt.lease_id = s.lease_id
    left join first_uncovered fu on fu.lease_id = s.lease_id
    left join rent_unpaid ru     on ru.lease_id = s.lease_id
    left join split sp           on sp.lease_id = s.lease_id
  )
  select r.lease_id,
         r.tenant_id,
         r.tenant_name,
         r.tenant_phone,
         r.property_id,
         r.property_name,
         r.unit_label,
         r.unpaid_rent_months,
         r.outstanding,
         r.current_month_due,
         r.arrears_due,
         r.expected_payment_date,
         r.oldest_unpaid,
         coalesce(r.expected_payment_date, r.oldest_unpaid),
         (p_as_of - coalesce(r.expected_payment_date, r.oldest_unpaid))::int,
         r.lease_status,
         case
           when r.expected_payment_date is not null
                and r.expected_payment_date < p_as_of then 'expected_date_missed'
           when r.expected_payment_date is not null   then 'expected_date_today'
           else 'overdue_no_expected_date'
         end
  from ranked r
  where (r.outstanding > 0 or r.unpaid_count > 0)
    and (
      (r.expected_payment_date is not null and r.expected_payment_date <= p_as_of)
      or (r.expected_payment_date is null
          and r.oldest_unpaid is not null
          and r.oldest_unpaid < p_as_of)
    )
  -- Longest overdue first, then most months behind, then the largest bill.
  -- Months rank above rupees deliberately: four months of unpaid rent on a unit
  -- with no meter would otherwise sort below 200 of electricity.
  order by coalesce(r.expected_payment_date, r.oldest_unpaid) asc,
           r.unpaid_count desc,
           r.outstanding desc,
           r.tenant_name asc;
$$;

comment on function public.get_follow_up_today(date) is
  'The follow-up list. A lease appears when it owes money (electricity and charges) or has a raised rent month nobody has ticked, and the chase date has arrived. total_outstanding is rupees of utilities and charges only, split by current_month_due and arrears_due which always sum to it; unpaid_rent_months names the months, because this system does not hold what rent is worth.';

revoke all on function public.get_follow_up_today(date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_follow_up_today(date) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_follow_up_today(date) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_follow_up_today(date) to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- Prove the two halves add up, and prove the IST default survived.
--
-- The first is the invariant the message depends on. The second is the mistake
-- this codebase has already made three times.
-- -----------------------------------------------------------------------------
do $verify$
declare
  v_bad int;
  v_def text;
begin
  select count(*) into v_bad
    from public.get_follow_up_today()
   where round(current_month_due + arrears_due, 2) <> round(total_outstanding, 2);

  if v_bad > 0 then
    raise exception
      'get_follow_up_today: % row(s) where current_month_due + arrears_due <> total_outstanding',
      v_bad;
  end if;

  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_follow_up_today';

  if position('DEFAULT CURRENT_DATE' in upper(v_def)) > 0 then
    raise exception
      'get_follow_up_today: the Asia/Kolkata default was lost again - see 20260822000750.';
  end if;
end
$verify$;
