-- =============================================================================
-- 20260822000300_follow_up_with_rent_ticks.sql
--
-- Step 3 of 5. The follow-up list learns about rent reminders.
--
-- THIS IS THE MIGRATION THAT KEEPS THE PRODUCT WORKING. Without it, removing
-- rent amounts empties the chase screen: membership is
-- `greatest(total_due - total_paid, 0) > 0` (20260801000200:132), so a tenant
-- three months behind on rent, on a unit with no sub-meter and no charges,
-- produces total_due = 0 and never appears at all. The office would be looking
-- at a list of people who owe electricity and calling it the collection
-- position.
--
-- WHAT CHANGES IN THE SIGNATURE
--
--   rent_amount              numeric  REMOVED — this system no longer holds it.
--   unpaid_rent_months       integer  ADDED — how many raised months are unticked.
--   oldest_unpaid_rent_month date     ADDED — which month they fell behind from.
--
-- total_outstanding keeps its name and honestly changes meaning: it is now
-- electricity and charges only. Renaming it would have touched five screens for
-- no gain, and the column beside it says plainly that rent is counted in months
-- rather than rupees.
--
-- DROP then CREATE, because changing the return type cannot be done with
-- `create or replace` (42P13). The grants go with the dropped function and are
-- restored at the bottom — the step that is easy to miss and that fails the
-- screen with 42501 the moment it is.
--
-- Safe to restate from source: unlike generate_rent_dues and
-- get_tenant_statement, this function has never been patched in the catalog. Its
-- last full definition is 20260801000200:25-142, and this is that, with the rent
-- parts replaced.
-- =============================================================================

drop function if exists public.get_follow_up_today(date);

create or replace function public.get_follow_up_today(p_as_of date default (now() at time zone 'Asia/Kolkata')::date)
returns table (
  lease_id                 uuid,
  tenant_id                uuid,
  tenant_name              text,
  tenant_phone             text,
  property_id              uuid,
  property_name            text,
  unit_label               text,
  unpaid_rent_months       integer,
  oldest_unpaid_rent_month date,
  total_outstanding        numeric,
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
  -- Rent, counted in months rather than money.
  --
  -- `due_date <= p_as_of` matters: generation raises a month when its due date
  -- arrives, so a reminder for a month that has not fallen due yet is not an
  -- arrear and must not put anybody on the chase list.
  rent_unpaid as (
    select rp.lease_id,
           count(*)::int        as unpaid_months,
           min(rp.period_start) as oldest_month,
           min(rp.due_date)     as oldest_due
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
  -- The oldest thing outstanding of EITHER kind. least() ignores NULLs in
  -- Postgres, so a lease behind only on rent takes the rent date and one behind
  -- only on electricity takes the due date, with no coalesce gymnastics.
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
           coalesce(ru.unpaid_months, 0)                             as unpaid_rent_months,
           ru.oldest_month                                           as oldest_unpaid_rent_month,
           greatest(tt.total_due - tt.total_paid, 0)::numeric(14, 2) as outstanding,
           least(fu.oldest_unpaid_due_date, ru.oldest_due)           as oldest_unpaid
    from scoped s
    join totals tt               on tt.lease_id = s.lease_id
    left join first_uncovered fu on fu.lease_id = s.lease_id
    left join rent_unpaid ru     on ru.lease_id = s.lease_id
  )
  select r.lease_id,
         r.tenant_id,
         r.tenant_name,
         r.tenant_phone,
         r.property_id,
         r.property_name,
         r.unit_label,
         r.unpaid_rent_months,
         r.oldest_unpaid_rent_month,
         r.outstanding,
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
  -- Owes money, or owes a month, or both.
  where (r.outstanding > 0 or r.unpaid_rent_months > 0)
    and (
      (r.expected_payment_date is not null and r.expected_payment_date <= p_as_of)
      or (r.expected_payment_date is null
          and r.oldest_unpaid is not null
          and r.oldest_unpaid < p_as_of)
    )
  -- Longest overdue first, then most months behind, then the largest bill.
  -- Months rank above rupees deliberately: a tenant four months behind on rent
  -- with no meter would otherwise sort below one who owes 200 of electricity.
  order by coalesce(r.expected_payment_date, r.oldest_unpaid) asc,
           r.unpaid_rent_months desc,
           r.outstanding desc,
           r.tenant_name asc;
$$;

comment on function public.get_follow_up_today(date) is
  'The follow-up list. A lease appears when it owes money (electricity and charges) or has a raised rent month nobody has ticked, and the chase date has arrived. total_outstanding is rupees of utilities and charges only; rent is reported as unpaid_rent_months, because this system no longer holds what rent is worth.';

-- The grants the DROP took with it.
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
