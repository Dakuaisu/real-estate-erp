-- =============================================================================
-- 20260801000200_query_shapes.sql
-- The three list queries, rewritten from correlated subqueries to grouped joins.
-- No behaviour changes; the results are asserted identical by the existing suite,
-- including the randomised cross-check against the FIFO walk.
--
-- Each of these previously computed a lease's totals like this:
--
--     coalesce((select sum(rd.amount) from rent_dues rd where rd.lease_id = s.lease_id), 0)
--
-- which is one subquery execution per lease, per column — two thousand scans for
-- a thousand leases. Aggregating each table once and joining does the same work
-- in a single hash pass.
--
-- The window function in get_follow_up_today() also ran over every rent period
-- in the database. It now runs only over leases that actually owe something,
-- which on a healthy portfolio is a small minority of them.
--
-- The RLS rewrite in the previous migration is what made these visible: with
-- per-row policy checks removed, the correlated subqueries became the next
-- bottleneck rather than being lost in the noise.
-- =============================================================================


create or replace function public.get_follow_up_today(p_as_of date default current_date)
returns table (
  lease_id               uuid,
  tenant_id              uuid,
  tenant_name            text,
  tenant_phone           text,
  property_id            uuid,
  property_name          text,
  unit_label             text,
  rent_amount            numeric,
  total_outstanding      numeric,
  expected_payment_date  date,
  oldest_unpaid_due_date date,
  urgency_date           date,
  days_late              integer,
  lease_status           lease_status,
  reason                 text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped as (
    select l.id            as lease_id,
           l.tenant_id     as tenant_id,
           l.rent_amount   as rent_amount,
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
  -- One pass each, hash aggregated, instead of two subqueries per lease.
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
  -- Only leases that owe anything need their periods walked. On a portfolio
  -- that is mostly paid up this is the difference between the window function
  -- sorting every rent period ever raised and sorting a handful.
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
  )
  select s.lease_id,
         s.tenant_id,
         s.tenant_name,
         s.tenant_phone,
         s.property_id,
         s.property_name,
         s.unit_label,
         s.rent_amount,
         greatest(tt.total_due - tt.total_paid, 0)::numeric(14, 2),
         s.expected_payment_date,
         fu.oldest_unpaid_due_date,
         coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date),
         (p_as_of - coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date))::int,
         s.lease_status,
         case
           when s.expected_payment_date is not null
                and s.expected_payment_date < p_as_of then 'expected_date_missed'
           when s.expected_payment_date is not null   then 'expected_date_today'
           else 'overdue_no_expected_date'
         end
  from scoped s
  join totals tt         on tt.lease_id = s.lease_id
  left join first_uncovered fu on fu.lease_id = s.lease_id
  where greatest(tt.total_due - tt.total_paid, 0) > 0
    and (
      (s.expected_payment_date is not null and s.expected_payment_date <= p_as_of)
      or (s.expected_payment_date is null
          and fu.oldest_unpaid_due_date is not null
          and fu.oldest_unpaid_due_date < p_as_of)
    )
  order by coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date) asc,
           greatest(tt.total_due - tt.total_paid, 0) desc,
           s.tenant_name asc;
$$;


create or replace function public.get_tenant_directory()
returns table (
  tenant_id         uuid,
  tenant_name       text,
  tenant_phone      text,
  tenant_email      text,
  drive_folder_id   text,
  created_at        timestamptz,
  lease_count       integer,
  active_lease_count integer,
  property_ids      uuid[],
  property_names    text[],
  unit_labels       text[],
  total_outstanding numeric
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm group by pm.lease_id
  ),
  lease_totals as (
    select l.id          as lease_id,
           l.tenant_id   as tenant_id,
           l.status      as lease_status,
           u.property_id as property_id,
           u.label       as unit_label,
           pr.name       as property_name,
           -- Floored per lease, not per tenant: someone 5,000 in credit on one
           -- flat and 5,000 in arrears on another owes 5,000 (ASSUMPTIONS 3.14).
           greatest(coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0) as outstanding
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    left join due_by_lease  d on d.lease_id = l.id
    left join paid_by_lease p on p.lease_id = l.id
  )
  select t.id,
         t.name,
         t.phone,
         t.email,
         t.drive_folder_id,
         t.created_at,
         count(lt.lease_id)::int,
         count(lt.lease_id) filter (where lt.lease_status = 'active')::int,
         coalesce(array_agg(distinct lt.property_id) filter (where lt.property_id is not null),
                  '{}'::uuid[]),
         coalesce(array_agg(distinct lt.property_name) filter (where lt.property_name is not null),
                  '{}'::text[]),
         coalesce(array_agg(distinct lt.unit_label) filter (where lt.unit_label is not null),
                  '{}'::text[]),
         coalesce(sum(lt.outstanding), 0)::numeric(14, 2)
  from public.tenants t
  left join lease_totals lt on lt.tenant_id = t.id
  group by t.id, t.name, t.phone, t.email, t.drive_folder_id, t.created_at
  order by t.name asc;
$$;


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
  with current_lease as (
    -- The lease that represents the unit right now: an active one if there is
    -- one, otherwise the most recent, so an empty flat still shows who left.
    select distinct on (l.unit_id)
           l.unit_id, l.id as lease_id, l.tenant_id, l.rent_amount,
           l.start_date, l.end_date, l.notice_given_on, l.status
    from public.leases l
    order by l.unit_id,
             (l.status = 'active') desc,
             l.start_date desc nulls last,
             l.created_at desc
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm group by pm.lease_id
  )
  select u.id,
         u.label,
         u.property_id,
         pr.name,
         u.availability,
         u.availability_note,
         case
           when u.availability <> 'available' then u.availability::text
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
  from public.units u
  join public.properties pr on pr.id = u.property_id
  left join current_lease cl on cl.unit_id = u.id
  left join public.tenants t on t.id = cl.tenant_id
  left join due_by_lease  d on d.lease_id = cl.lease_id
  left join paid_by_lease p on p.lease_id = cl.lease_id
  where p_property_id is null or u.property_id = p_property_id
  order by pr.name, u.label;
$$;
