-- Report rent ticks separately from money, through the caller's existing RLS.
-- Keep the statement's deployed IST date, scope warning, totals and grants.
do $patch$
declare
  v_src text := pg_get_functiondef('public.get_tenant_statement(uuid, date)'::regprocedure);
  v_from text;
  v_to text;
  v_old text[] := array[
    $from$  settled as ($from$,
    $from$'lines', coalesce(($from$,
    $from$join paid p          on p.lease_id  = sl.lease_id$from$,
    $from$where case when (select month from bounds) is not null$from$
  ];
  v_new text[] := array[
    $to$  shown_rent as (
    select rp.lease_id, jsonb_agg(jsonb_build_object(
             'period_start', rp.period_start,
             'due_date', rp.due_date,
             'received', rp.settled_at is not null
           ) order by rp.period_start) as months
    from scoped_leases sl
    join public.rent_periods rp on rp.lease_id = sl.lease_id
    cross join bounds b
    where case when b.month is not null then rp.period_start = b.month
               else rp.settled_at is null
                    and rp.due_date <= (now() at time zone 'Asia/Kolkata')::date end
    group by rp.lease_id
  ),
  settled as ($to$,
    $to$'rent_months', coalesce(rp.months, '[]'::jsonb),
               'lines', coalesce(($to$,
    $to$join paid p          on p.lease_id  = sl.lease_id
       left join shown_rent rp on rp.lease_id = sl.lease_id$to$,
    $to$where rp.lease_id is not null or case when (select month from bounds) is not null$to$
  ];
begin
  for i in 1..cardinality(v_old) loop
    v_from := v_old[i];
    v_to := v_new[i];
    if (length(v_src) - length(replace(v_src, v_from, ''))) <> length(v_from) then
      raise exception 'get_tenant_statement: expected exactly one occurrence for fragment %', i;
    end if;
    v_src := replace(v_src, v_from, v_to);
  end loop;
  execute v_src;
end
$patch$;

comment on function public.get_tenant_statement(uuid, date) is
  'RLS-scoped tenant statement. A month shows that month’s bills and rent receipt status; the account statement shows pending bills and due unticked rent months. Rent reminders carry no amount.';

-- The directory return types change. Recreate with the same arguments, access
-- and ordering, and count reminders by lease before joining either directory.
drop function public.get_tenant_directory();

create function public.get_tenant_directory()
returns table (
  tenant_id          uuid,
  tenant_name        text,
  tenant_phone       text,
  tenant_email       text,
  drive_folder_id    text,
  created_at         timestamptz,
  lease_count        integer,
  active_lease_count integer,
  property_ids       uuid[],
  property_names     text[],
  unit_labels        text[],
  total_outstanding  numeric,
  hidden_lease_count integer,
  unpaid_rent_count  integer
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
  rent_by_lease as (
    select rp.lease_id, count(*) as unpaid
    from public.rent_periods rp
    where rp.settled_at is null and rp.due_date <= (now() at time zone 'Asia/Kolkata')::date
    group by rp.lease_id
  ),
  lease_totals as (
    select l.id as lease_id, l.tenant_id, l.status as lease_status,
           u.property_id, u.label as unit_label, pr.name as property_name,
           -- Floor per lease: credit on one agreement never offsets another.
           greatest(coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0) as outstanding,
           r.unpaid
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    left join due_by_lease  d on d.lease_id = l.id
    left join paid_by_lease p on p.lease_id = l.id
    left join rent_by_lease r on r.lease_id = l.id
  ),
  totals as (
    select * from public.tenant_lease_totals()
  )
  select t.id, t.name, t.phone, t.email, t.drive_folder_id, t.created_at,
         count(lt.lease_id)::int,
         count(lt.lease_id) filter (where lt.lease_status = 'active')::int,
         coalesce(array_agg(distinct lt.property_id) filter (where lt.property_id is not null),
                  '{}'::uuid[]),
         coalesce(array_agg(distinct lt.property_name) filter (where lt.property_name is not null),
                  '{}'::text[]),
         coalesce(array_agg(distinct lt.unit_label) filter (where lt.unit_label is not null),
                  '{}'::text[]),
         coalesce(sum(lt.outstanding), 0)::numeric(14, 2),
         greatest(coalesce(max(tot.total_leases), 0) - count(lt.lease_id), 0)::int,
         coalesce(sum(lt.unpaid), 0)::int
  from public.tenants t
  left join lease_totals lt on lt.tenant_id = t.id
  left join totals tot on tot.tenant_id = t.id
  group by t.id, t.name, t.phone, t.email, t.drive_folder_id, t.created_at
  order by t.name asc;
$$;

comment on function public.get_tenant_directory() is
  'Tenant contact directory with RLS-scoped agreement totals, separate count of due unticked rent months, and a count of agreements outside the caller’s scope.';

drop function public.get_unit_directory(uuid);

create function public.get_unit_directory(p_property_id uuid default null)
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
  total_outstanding numeric,
  unpaid_rent_count integer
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
    -- Only the current agreement contributes to the unit's displayed balance.
    select l.unit_id, l.id as lease_id, l.tenant_id,
           l.start_date, l.end_date, l.notice_given_on
    from public.leases l
    where l.status = 'active' and l.unit_id in (select id from scoped_units)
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
  ),
  rent_by_lease as (
    select rp.lease_id, count(*) as unpaid
    from public.rent_periods rp
    where rp.lease_id in (select lease_id from current_lease)
      and rp.settled_at is null and rp.due_date <= (now() at time zone 'Asia/Kolkata')::date
    group by rp.lease_id
  )
  select su.id, su.label, su.property_id, pr.name, su.availability, su.availability_note,
         case
           when su.availability <> 'available' then su.availability::text
           when cl.notice_given_on is not null then 'notice_period'
           when cl.lease_id is not null then 'occupied'
           else 'vacant'
         end,
         cl.lease_id, cl.tenant_id, t.name, cl.start_date, cl.end_date, cl.notice_given_on,
         greatest(coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0)::numeric(14, 2),
         coalesce(r.unpaid, 0)::int
  from scoped_units su
  join public.properties pr on pr.id = su.property_id
  left join current_lease cl on cl.unit_id = su.id
  left join public.tenants t on t.id = cl.tenant_id
  left join due_by_lease  d on d.lease_id = cl.lease_id
  left join paid_by_lease p on p.lease_id = cl.lease_id
  left join rent_by_lease r on r.lease_id = cl.lease_id
  order by pr.name, su.label;
$$;

comment on function public.get_unit_directory(uuid) is
  'Every visible unit with its current lease, electricity and charges balance, and a separate count of due unticked rent months.';

revoke all on function public.get_tenant_directory(), public.get_unit_directory(uuid) from public, anon;
grant execute on function public.get_tenant_directory(), public.get_unit_directory(uuid) to authenticated, service_role;

comment on column public.rent_dues.kind is
  'Electricity and other charges are amount-bearing ledger lines. Rent reminders live in rent_periods and carry no amount; the legacy rent kind remains for compatibility.';
