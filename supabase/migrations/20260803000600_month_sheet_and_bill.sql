-- =============================================================================
-- The monthly collection sheet, and one tenant's bill for a month.
--
-- Both are reads. Nothing here stores a bill, numbers a bill, or creates a
-- document — Section 11 rules that out and this does not go near it. These
-- assemble figures that already exist in rent_dues, electricity_readings and
-- payments, in the shape the office already works in: one line per shop for the
-- month, and one sheet of paper per tenant.
--
-- The arithmetic that matters is which part of a tenant's arrears belongs to
-- WHICH month, and that is not a sum — it is the FIFO walk, because a payment
-- lands on the oldest unpaid line first. Both functions therefore recompute the
-- allocation rather than subtracting totals, and they do it the way
-- get_lease_balance does since 20260803000200: one window function over the
-- ordered dues, no loop, no per-lease call.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Every due line of every lease on a property, with its FIFO settlement.
--
-- The building block for both functions below. Set-based across the whole
-- property in one pass: the alternative is calling get_lease_balance once per
-- unit, which is the N+1 that 20260802000100 exists to remove.
-- ---------------------------------------------------------------------------
create or replace function public.settled_dues_for_leases(p_lease_ids uuid[])
returns table (
  lease_id      uuid,
  rent_due_id   uuid,
  kind          due_kind,
  label         text,
  period_start  date,
  period_end    date,
  due_date      date,
  amount        numeric(14, 2),
  covered       numeric(14, 2),
  outstanding   numeric(14, 2)
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with pool as (
    select pm.lease_id, coalesce(sum(pm.amount), 0)::numeric(14, 2) as paid
    from public.payments pm
    where pm.lease_id = any(p_lease_ids)
    group by pm.lease_id
  ),
  ordered as (
    select rd.lease_id, rd.id, rd.kind, rd.label, rd.period_start, rd.period_end,
           rd.due_date, rd.amount,
           coalesce(sum(rd.amount) over (
             partition by rd.lease_id
             order by rd.due_date, rd.period_start, rd.kind, coalesce(rd.label, ''), rd.id
             rows between unbounded preceding and 1 preceding
           ), 0) as due_before
    from public.rent_dues rd
    where rd.lease_id = any(p_lease_ids)
  )
  select o.lease_id, o.id, o.kind, o.label, o.period_start, o.period_end, o.due_date,
         o.amount,
         greatest(least(o.amount, coalesce(p.paid, 0) - o.due_before), 0)::numeric(14, 2),
         (o.amount - greatest(least(o.amount, coalesce(p.paid, 0) - o.due_before), 0))::numeric(14, 2)
  from ordered o
  left join pool p on p.lease_id = o.lease_id;
$$;

comment on function public.settled_dues_for_leases(uuid[]) is
  'Every due line of the given leases with its FIFO settlement, computed in one pass. Same arithmetic as get_lease_balance, for many leases at once.';

revoke all on function public.settled_dues_for_leases(uuid[]) from public;
grant execute on function public.settled_dues_for_leases(uuid[]) to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- One row per unit in a property for one month: the collection sheet.
--
-- Every unit, not only the occupied ones, so the sheet mirrors the building and
-- an empty shop is visibly empty rather than absent.
-- ---------------------------------------------------------------------------
create or replace function public.get_property_month_sheet(
  p_property_id uuid,
  p_month       date default current_date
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
  rent_amount         numeric(14, 2),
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
  -- The lease this sheet is about. One that billed in the month if there is
  -- one, because that is whose figures the month holds; otherwise whoever is
  -- there now, so a newly let shop still shows its tenant.
  current_lease as (
    select distinct on (l.unit_id)
           l.unit_id, l.id as lease_id, l.tenant_id, l.rent_amount
    from public.leases l
    where l.unit_id in (select id from scoped_units)
    order by l.unit_id,
             (exists (
               select 1 from public.rent_dues rd
               where rd.lease_id = l.id
                 and rd.period_start = (select start from month)
             )) desc,
             (l.status = 'active') desc,
             l.start_date desc nulls last,
             l.created_at desc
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
             where s.kind = 'rent' and s.period_start = (select start from month)
           ) as rent_amount,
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
         pl.rent_amount,
         coalesce(pl.other_charges, 0)::numeric(14, 2),
         coalesce(pl.month_total, 0)::numeric(14, 2),
         coalesce(pl.pending_before, 0)::numeric(14, 2),
         coalesce(pl.total_due, 0)::numeric(14, 2)
  from scoped_units su
  left join current_lease cl on cl.unit_id = su.id
  left join public.tenants t on t.id = cl.tenant_id
  left join per_lease pl on pl.lease_id = cl.lease_id
  left join public.electricity_readings er
         on er.lease_id = cl.lease_id
        and er.period_start = (select start from month)
  order by su.label;
$$;

comment on function public.get_property_month_sheet(uuid, date) is
  'One row per unit for one month: meter readings, electricity, rent, arrears from earlier months and the total owed now. Vacant units come back with blanks so the sheet matches the building.';

revoke all on function public.get_property_month_sheet(uuid, date) from public;
grant execute on function public.get_property_month_sheet(uuid, date) to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- One tenant's bill for one month.
--
-- This month only, by your decision on 1 August — rent, electricity with the
-- readings it was worked out from, and any charges. Arrears are deliberately
-- not on it. That makes the wording load-bearing: the figure at the bottom is
-- "total for August", never "total due", because those are different numbers
-- for a tenant who is behind and the bill must not claim to be the second.
--
-- `amount_due_this_month` is what is still unpaid OF THESE LINES after the FIFO
-- walk, which is not the same as the total minus payments made this month: a
-- payment lands on the oldest unpaid line first, so money paid in August may
-- well have settled June.
-- ---------------------------------------------------------------------------
create or replace function public.get_lease_month_bill(
  p_lease_id uuid,
  p_month    date default current_date
)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with month as (
    select date_trunc('month', p_month)::date as start
  ),
  lease as (
    select l.id, l.rent_amount, l.due_day, l.electricity_rate,
           t.name as tenant_name, t.phone as tenant_phone,
           u.label as unit_label,
           pr.name as property_name, pr.address as property_address
    from public.leases l
    left join public.tenants t     on t.id = l.tenant_id
    left join public.units u       on u.id = l.unit_id
    left join public.properties pr on pr.id = u.property_id
    where l.id = p_lease_id
  ),
  lines as (
    select s.*,
           er.opening_reading, er.closing_reading, er.units_consumed, er.rate_per_unit
    from public.settled_dues_for_leases(array[p_lease_id]) s
    left join public.electricity_readings er
           on er.lease_id = s.lease_id
          and er.period_start = s.period_start
          and s.kind = 'electricity'
    where s.period_start = (select start from month)
  )
  select jsonb_build_object(
    'lease_id',        l.id,
    'month',           (select start from month),
    'tenant_name',     l.tenant_name,
    'tenant_phone',    l.tenant_phone,
    'unit_label',      l.unit_label,
    'property_name',   l.property_name,
    'property_address', l.property_address,
    'due_date',        (select min(due_date) from lines),
    'lines', coalesce((
      select jsonb_agg(jsonb_build_object(
               'rent_due_id',     ln.rent_due_id,
               'kind',            ln.kind,
               'label',           ln.label,
               'amount',          ln.amount,
               'covered',         ln.covered,
               'outstanding',     ln.outstanding,
               'opening_reading', ln.opening_reading,
               'closing_reading', ln.closing_reading,
               'units_consumed',  ln.units_consumed,
               'rate_per_unit',   ln.rate_per_unit)
               order by ln.kind, coalesce(ln.label, ''))
      from lines ln
    ), '[]'::jsonb),
    'month_total',           coalesce((select sum(amount) from lines), 0),
    'amount_due_this_month', coalesce((select sum(outstanding) from lines), 0)
  )
  from lease l;
$$;

comment on function public.get_lease_month_bill(uuid, date) is
  'One month of a lease as a bill: rent, electricity with the readings behind it, and charges. This month only — arrears are not included, so the total is "for this month", never "due".';

revoke all on function public.get_lease_month_bill(uuid, date) from public;
grant execute on function public.get_lease_month_bill(uuid, date) to authenticated, service_role;
