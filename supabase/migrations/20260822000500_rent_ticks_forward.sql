-- =============================================================================
-- 20260822000500_rent_ticks_forward.sql
--
-- Re-applies what 20260822000400 reverted, now that the screens exist to make it
-- usable. Generation raises rent REMINDERS, the owner's banner watches the right
-- table, and the follow-up list counts unticked months alongside the rupees.
--
-- ONE THING IS DIFFERENT FROM THE FIRST ATTEMPT, and it is why this exists as a
-- new migration rather than a re-run: the follow-up list returns the MONTHS
-- themselves, not a count of them.
--
--   unpaid_rent_months  date[]   ordered oldest first
--
-- The WhatsApp reminder names them — "plus rent for August 2026, September 2026
-- and October 2026" — and it cannot do that from an integer. Rent carries a
-- month and never a figure, because the tenant knows their own rent and this
-- system deliberately does not (src/lib/whatsapp.ts, owedClause).
--
-- This migration is safe to apply on its own: it changes what generation writes
-- and what the chase list counts, but destroys nothing. leases.rent_amount and
-- the existing rent dues are still there afterwards. 20260822000700 is the one
-- that cannot be undone.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Generation raises reminders again. Same two surgical patches as
--    20260822000200, against a function that has now been rewritten in the
--    catalog nine times — restating it from any .sql file would revert the
--    p_from anchor, the renewal-gap cursor, its narrowing, and the renewal
--    branch.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text :=
       E'      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, \'rent\')\n'
    || E'      on conflict (lease_id, period_start) where kind = \'rent\' do nothing;';
  v_to   constant text :=
       E'      insert into public.rent_periods (lease_id, period_start, period_end, due_date)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due)\n'
    || E'      on conflict (lease_id, period_start) do nothing;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception
      'generate_rent_dues: the rent insert was not found — refusing to guess. Was 20260822000400 applied?';
  end if;

  execute replace(v_old, v_from, v_to);
end
$gen$;

do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text := E'    select l.id, l.rent_amount, l.due_day, l.start_date, l.end_date,';
  v_to   constant text := E'    select l.id, l.due_day, l.start_date, l.end_date,';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception 'generate_rent_dues: the cursor select list was not found — refusing to guess.';
  end if;

  execute replace(v_old, v_from, v_to);
end
$gen$;

comment on function public.generate_rent_dues(date, int, date) is
  'Nightly job. Raises a rent REMINDER (public.rent_periods) for every month whose due date has passed and which is not already raised, and raises the active recurring charges for those months as rent_dues. It does not price rent — the amount is not held by this system.';


-- -----------------------------------------------------------------------------
-- 2. The owner's generation banner watches rent_periods.
-- -----------------------------------------------------------------------------
do $health$
declare
  v_old  text;
  v_from constant text :=
       E'      select 1 from public.rent_dues rd\n'
    || E'      where rd.lease_id = l.id\n'
    || E'        and rd.period_start = m.period_start\n'
    || E'        and rd.kind = \'rent\'';
  v_to   constant text :=
       E'      select 1 from public.rent_periods rp\n'
    || E'      where rp.lease_id = l.id\n'
    || E'        and rp.period_start = m.period_start';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position(v_from in v_old) = 0 then
    raise exception 'rent_generation_health: the missing-rent-row probe was not found.';
  end if;

  execute replace(v_old, v_from, v_to);
end
$health$;


-- -----------------------------------------------------------------------------
-- 3. The follow-up list.
--
-- Membership becomes "owes money OR owes a month". Without that, a tenant with
-- no sub-meter and no charges produces total_due = 0 and never appears at all —
-- the collections screen would quietly stop listing the people who owe rent,
-- which is most of them.
--
-- total_outstanding keeps its name and honestly changes meaning: electricity and
-- charges only. The array beside it says how rent is now counted.
-- -----------------------------------------------------------------------------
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
  unpaid_rent_months       date[],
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
  'The follow-up list. A lease appears when it owes money (electricity and charges) or has a raised rent month nobody has ticked, and the chase date has arrived. total_outstanding is rupees of utilities and charges only; unpaid_rent_months names the months, because this system does not hold what rent is worth.';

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
