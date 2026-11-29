-- =============================================================================
-- 20260822000700_sheet_and_units_shed_rent.sql
--
-- Step 5 of 6. The two functions whose RETURN SIGNATURE names rent_amount.
-- Neither can be patched in place — changing a returns-table column is 42P13 —
-- so both are dropped and recreated, and both have their grants restored at the
-- bottom. Neither has ever been catalog-patched, so nothing is at risk of being
-- reverted here.
--
-- THE MONTH SHEET KEEPS A RENT COLUMN. It changes from a figure to a state.
--
--   rent_amount  numeric  ->  rent_received  boolean
--
-- This is the printed sheet the office works from, and simply deleting rent from
-- it would leave the one artefact a human carries around unable to answer the
-- first question they ask of it. A tick is not as good as a figure, but "have we
-- had this month's rent from Shop 12" is still the question, and the sheet can
-- still answer it. NULL means no rent month was raised for that unit at all.
--
-- month_total, pending_before and total_due honestly become electricity and
-- charges only. They were already sums over rent_dues, and rent has left it.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. get_property_month_sheet.
-- -----------------------------------------------------------------------------
drop function if exists public.get_property_month_sheet(uuid, date);

create or replace function public.get_property_month_sheet(
  p_property_id uuid,
  p_month       date default (now() at time zone 'Asia/Kolkata')::date
)
returns table (
  unit_id             uuid,
  unit_label          text,
  tenant_name         text,
  tenant_phone        text,
  lease_id            uuid,
  opening_reading     numeric(12, 2),
  closing_reading     numeric(12, 2),
  units_consumed      numeric(12, 2),
  rate_per_unit       numeric(10, 2),
  electricity_amount  numeric(14, 2),
  rent_received       boolean,
  other_charges       numeric(14, 2),
  month_total         numeric(14, 2),
  pending_before      numeric(14, 2),
  total_due           numeric(14, 2)
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with month as (
    select date_trunc('month', p_month)::date as start
  ),
  scoped_units as (
    select u.id, u.label
    from public.units u
    where u.property_id = p_property_id
  ),
  -- The lease this sheet is about. One that was LIVE in the month if there is
  -- one, because that is whose figures the month holds; otherwise whoever is
  -- there now, so a newly let shop still shows its tenant.
  --
  -- The liveness test reads rent_periods rather than rent_dues. A rent due is no
  -- longer raised, and a lease with no meter and no recurring charge would have
  -- no rent_dues row at all — so the old test would have stopped recognising
  -- exactly the plainest tenancies.
  current_lease as (
    select distinct on (l.unit_id)
           l.unit_id, l.id as lease_id, l.tenant_id
    from public.leases l
    where l.unit_id in (select id from scoped_units)
    order by l.unit_id,
             (exists (
               select 1 from public.rent_periods rp
               where rp.lease_id = l.id
                 and rp.period_start = (select start from month)
             )) desc,
             (l.status = 'active') desc,
             l.start_date desc nulls last,
             l.created_at desc
  ),
  -- Whether the month's rent has been ticked. NULL when no month was raised.
  rent_state as (
    select rp.lease_id, (rp.settled_at is not null) as received
    from public.rent_periods rp
    where rp.lease_id in (select lease_id from current_lease)
      and rp.period_start = (select start from month)
  ),
  settled as (
    select s.*
    from public.settled_dues_for_leases(
           array(select lease_id from current_lease)
         ) s
  ),
  per_lease as (
    select cl.lease_id,
           sum(s.amount) filter (
             where s.kind = 'charge' and s.period_start = (select start from month)
           ) as other_charges,
           sum(s.amount) filter (
             where s.period_start = (select start from month)
           ) as month_total,
           sum(s.outstanding) filter (
             where s.period_start < (select start from month)
           ) as pending_before,
           sum(s.outstanding) as total_due
    from current_lease cl
    left join settled s on s.lease_id = cl.lease_id
    group by cl.lease_id
  )
  select su.id,
         su.label,
         t.name,
         t.phone,
         cl.lease_id,
         er.opening_reading,
         er.closing_reading,
         er.units_consumed,
         er.rate_per_unit,
         er.amount,
         rs.received,
         coalesce(pl.other_charges, 0)::numeric(14, 2),
         coalesce(pl.month_total, 0)::numeric(14, 2),
         coalesce(pl.pending_before, 0)::numeric(14, 2),
         coalesce(pl.total_due, 0)::numeric(14, 2)
  from scoped_units su
  left join current_lease cl on cl.unit_id = su.id
  left join public.tenants t on t.id = cl.tenant_id
  left join per_lease pl on pl.lease_id = cl.lease_id
  left join rent_state rs on rs.lease_id = cl.lease_id
  left join public.electricity_readings er
         on er.lease_id = cl.lease_id
        and er.period_start = (select start from month)
  order by su.label;
$$;

comment on function public.get_property_month_sheet(uuid, date) is
  'One property''s month on one sheet. rent_received is a tick rather than a figure — this system does not hold what rent is worth. Every money column is electricity and charges.';


-- -----------------------------------------------------------------------------
-- 2. get_unit_directory.
--
-- RESTATED, not patched, and the first attempt at patching it is why.
--
-- pg_get_functiondef does NOT echo a signature back. The body comes from
-- prosrc verbatim, but RETURNS TABLE is rebuilt from the catalog and
-- reformatted, so the aligned whitespace in 20260802000100 is not what comes
-- out and no anchor written against the source file could ever match it. The
-- guard caught that on the first run rather than silently leaving the column in
-- place, which is what the guards are for.
--
-- This definition is 20260802000100's get_unit_directory block, copied
-- mechanically with exactly three lines removed: the returns-table column, the
-- current_lease select item, and the output expression. Nothing was retyped.
-- -----------------------------------------------------------------------------
drop function if exists public.get_unit_directory(uuid);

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
           l.unit_id, l.id as lease_id, l.tenant_id,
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

comment on function public.get_unit_directory(uuid) is
  'Every unit with the lease that represents it now. No rent figure — this system does not hold one. total_outstanding is electricity and charges.';


-- -----------------------------------------------------------------------------
-- 3. The grants both DROPs took with them.
-- -----------------------------------------------------------------------------
revoke all on function public.get_property_month_sheet(uuid, date) from public;
revoke all on function public.get_unit_directory(uuid) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_property_month_sheet(uuid, date) from anon';
    execute 'revoke all on function public.get_unit_directory(uuid) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_property_month_sheet(uuid, date) to authenticated';
    execute 'grant execute on function public.get_unit_directory(uuid) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_property_month_sheet(uuid, date) to service_role';
    execute 'grant execute on function public.get_unit_directory(uuid) to service_role';
  end if;
end $$;
