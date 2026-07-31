-- =============================================================================
-- 20260730000900_tenant_directory.sql
--
-- One row per tenant, with the properties they occupy and what they currently
-- owe, so the tenant list can be searched and filtered without the browser
-- issuing a balance call per tenant.
--
-- Why a function rather than a view: the outstanding figure has to agree with
-- get_lease_balance() and get_follow_up_today(), and that agreement comes from
-- the same identity all three rely on — FIFO moves coverage between periods but
-- never changes the totals, so a tenant's outstanding is simply their dues minus
-- their payments, floored at zero per lease. Flooring per lease and not per
-- tenant matters: a tenant who is 5,000 in credit on one flat and 5,000 in
-- arrears on another owes 5,000 and must not read as settled.
--
-- SECURITY INVOKER, so a property_manager sees exactly the tenants their RLS
-- policies admit and no role logic appears here. Tenants with no lease at all
-- are included — a manager who has just added a tenant needs to find them.
-- =============================================================================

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
  with lease_totals as (
    select l.id          as lease_id,
           l.tenant_id   as tenant_id,
           l.status      as lease_status,
           u.property_id as property_id,
           u.label       as unit_label,
           pr.name       as property_name,
           greatest(
             coalesce((select sum(rd.amount) from public.rent_dues rd
                        where rd.lease_id = l.id), 0)
             - coalesce((select sum(pm.amount) from public.payments pm
                          where pm.lease_id = l.id), 0),
             0
           ) as outstanding
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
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

comment on function public.get_tenant_directory() is
  'One row per visible tenant with their properties, units and total outstanding across all their leases. Backs search and filtering on the tenant list.';

revoke all on function public.get_tenant_directory() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_tenant_directory() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_tenant_directory() to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_tenant_directory() to service_role';
  end if;
end $$;
