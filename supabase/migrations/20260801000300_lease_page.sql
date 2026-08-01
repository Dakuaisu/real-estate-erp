-- =============================================================================
-- 20260801000300_lease_page.sql
-- Everything the lease record needs, in one call.
--
-- The screen previously made NINE round trips, and not in one go: five fired
-- from the page, then the charges, deposit, parties and history panels each
-- fetched on mount — so the second four could not even start until React had
-- rendered the first five. On a phone on mobile data that is two full latency
-- waves before the page settles.
--
-- One function, one round trip, and every piece computed on the server where the
-- data already is.
--
-- SECURITY INVOKER, so RLS applies exactly as it does to the individual queries
-- this replaces: a manager asking about a lease outside their assignments gets
-- NULL, not another property's figures. The nested get_lease_balance() and
-- get_lease_deposit() calls are SECURITY INVOKER too, so the caller's policies
-- follow all the way down.
-- =============================================================================

create or replace function public.get_lease_page(p_lease_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  select case when l.id is null then null else jsonb_build_object(
    'lease', to_jsonb(l) - 'unit_label' - 'property_id' - 'property_name'
             || jsonb_build_object(
                  'tenants', case when t.id is null then null else
                    jsonb_build_object('id', t.id, 'name', t.name, 'phone', t.phone) end,
                  'units', case when u.id is null then null else
                    jsonb_build_object(
                      'id', u.id, 'label', u.label,
                      'properties', case when pr.id is null then null else
                        jsonb_build_object('id', pr.id, 'name', pr.name) end
                    ) end
                ),

    'balance', public.get_lease_balance(l.id),
    'deposit', public.get_lease_deposit(l.id),

    'payments', coalesce((
      select jsonb_agg(to_jsonb(pm) order by pm.paid_date desc, pm.created_at desc)
      from public.payments pm where pm.lease_id = l.id
    ), '[]'::jsonb),

    'expected_payment_history', coalesce((
      select jsonb_agg(to_jsonb(h) order by h.resolved_at desc)
      from (
        select * from public.expected_payment_history eph
        where eph.lease_id = l.id
        order by eph.resolved_at desc limit 6
      ) h
    ), '[]'::jsonb),

    'electricity_readings', coalesce((
      select jsonb_agg(to_jsonb(r) order by r.period_start desc)
      from (
        select * from public.electricity_readings er
        where er.lease_id = l.id
        order by er.period_start desc limit 12
      ) r
    ), '[]'::jsonb),

    'charges', coalesce((
      select jsonb_agg(to_jsonb(lc) order by lc.name)
      from public.lease_charges lc where lc.lease_id = l.id
    ), '[]'::jsonb),

    'parties', coalesce((
      select jsonb_agg(to_jsonb(lp) order by lp.role, lp.name)
      from public.lease_parties lp where lp.lease_id = l.id
    ), '[]'::jsonb),

    -- Every agreement on the same unit, so the history panel needs no call of
    -- its own. Newest first, matching what it renders.
    'agreement_history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', h.id,
               'start_date', h.start_date,
               'end_date', h.end_date,
               'rent_amount', h.rent_amount,
               'status', h.status,
               'renewal_status', h.renewal_status,
               'renewed_from_lease_id', h.renewed_from_lease_id,
               'tenants', jsonb_build_object('name', ht.name))
               order by h.start_date desc nulls last, h.created_at desc)
      from public.leases h
      join public.tenants ht on ht.id = h.tenant_id
      where h.unit_id = l.unit_id
    ), '[]'::jsonb)
  ) end
  from public.leases l
  left join public.tenants t    on t.id = l.tenant_id
  left join public.units u      on u.id = l.unit_id
  left join public.properties pr on pr.id = u.property_id
  where l.id = p_lease_id;
$$;

comment on function public.get_lease_page(uuid) is
  'Everything the lease record screen renders, in one round trip. SECURITY INVOKER, so RLS scopes it exactly as the individual queries it replaces.';

revoke all on function public.get_lease_page(uuid) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_lease_page(uuid) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_lease_page(uuid) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_lease_page(uuid) to service_role';
  end if;
end $$;
