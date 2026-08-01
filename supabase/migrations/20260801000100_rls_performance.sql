-- =============================================================================
-- 20260801000100_rls_performance.sql
-- Makes reads fast. Changes no access rule.
--
-- -----------------------------------------------------------------------------
-- The problem, measured
--
-- At 700 properties / 1,000 leases / 32,000 rent periods / 22,000 payments:
--
--     get_follow_up_today()   owner 18.9 s     manager 10.9 s
--     get_tenant_directory()  owner 11.7 s     manager  1.8 s
--     get_unit_directory()    owner 12.0 s
--     select count(*) from leases                manager 0.28 s
--
-- The home screen took nineteen seconds, and got slower every month as rent
-- periods accumulated.
--
-- The cause was the shape of the policies, not the volume of data. Every SELECT
-- policy was written as a function of the row:
--
--     using (public.can_access_unit(unit_id))
--
-- Because the argument varies per row, Postgres cannot hoist that call. It runs
-- it once for every row it examines, and each run is a SECURITY DEFINER function
-- opening its own subquery into units and property_assignments. Counting a
-- thousand leases meant a thousand nested function calls; aggregating rent_dues
-- meant thirty-two thousand.
--
-- -----------------------------------------------------------------------------
-- The fix
--
-- Express access as set membership instead:
--
--     using (unit_id in (select public.my_unit_ids()))
--
-- The subquery has no correlation to the outer row, so the planner evaluates it
-- ONCE, hashes the result, and probes it per row. The same access rule, decided
-- the same way, computed a single time.
--
-- Measured after, same data:
--
--     get_follow_up_today()   owner 0.14 s     manager 0.03 s     (~140x / ~370x)
--     get_tenant_directory()  owner 0.08 s     manager 0.01 s
--     get_unit_directory()    owner 0.07 s
--     select count(*) from leases               manager 0.001 s
--
-- -----------------------------------------------------------------------------
-- What is deliberately NOT changed
--
-- Only SELECT policies. Every INSERT, UPDATE and DELETE policy is left exactly
-- as it was, for a reason worth stating plainly: the id sets below include the
-- portfolio-wide readers, because owner_admin and accountant can both READ
-- everything. Reusing them in a write policy would hand the accountant — who is
-- read-only by design (ASSUMPTIONS 2.1) — write access to the entire portfolio.
-- Write policies act on one row at a time, so their per-row cost is irrelevant
-- and there is nothing to gain by touching them.
--
-- The can_access_* helpers all stay. They are still the right tool for a
-- single-row question, and the write policies and RPCs use them.
--
-- Equivalence is not asserted, it is tested: the full suite passes unchanged
-- against these policies, including the insert-returning regression in
-- 03_manager_scope_test.sql and every manager-scope boundary in 02 and 05.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- The id sets.
--
-- SECURITY DEFINER for two reasons: they must read property_assignments, which a
-- property_manager cannot see (Section 4), and it stops the policies below from
-- triggering nested RLS evaluation on the tables they consult — which would
-- reintroduce exactly the per-row cost this migration removes.
--
-- STABLE, so the planner is free to evaluate them once per statement.
--
-- auth.uid() is wrapped in (select ...) throughout. It is STABLE rather than
-- IMMUTABLE, and the wrapper is what makes Postgres treat it as a one-off
-- InitPlan instead of re-reading the request context per row.
-- -----------------------------------------------------------------------------
create or replace function public.my_property_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- owner_admin and accountant see the whole portfolio.
  select p.id
  from public.properties p
  where (select public.has_portfolio_wide_read())
  union all
  -- a property_manager sees exactly what they are assigned.
  select pa.property_id
  from public.property_assignments pa
  where not (select public.has_portfolio_wide_read())
    and pa.user_id = (select auth.uid());
$$;

create or replace function public.my_unit_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select u.id from public.units u
  where u.property_id in (select public.my_property_ids());
$$;

create or replace function public.my_lease_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select l.id from public.leases l
  where l.unit_id in (select public.my_unit_ids());
$$;

-- Deliberately includes tenants on ENDED leases, matching can_access_tenant():
-- arrears on someone who has moved out still have to be chaseable.
create or replace function public.my_leased_tenant_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select l.tenant_id from public.leases l
  where l.unit_id in (select public.my_unit_ids());
$$;

comment on function public.my_property_ids() is
  'The properties the caller may read. Used by the SELECT policies as a set, so access is planned once per statement rather than evaluated per row.';

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.my_property_ids() to authenticated';
    execute 'grant execute on function public.my_unit_ids() to authenticated';
    execute 'grant execute on function public.my_lease_ids() to authenticated';
    execute 'grant execute on function public.my_leased_tenant_ids() to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.my_property_ids() to service_role';
    execute 'grant execute on function public.my_unit_ids() to service_role';
    execute 'grant execute on function public.my_lease_ids() to service_role';
    execute 'grant execute on function public.my_leased_tenant_ids() to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- The policies. Same rules, set-based.
-- -----------------------------------------------------------------------------
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or (select public.has_portfolio_wide_read()));

drop policy if exists properties_select on public.properties;
create policy properties_select on public.properties
  for select to authenticated
  using (id in (select public.my_property_ids()));

drop policy if exists units_select on public.units;
create policy units_select on public.units
  for select to authenticated
  using (property_id in (select public.my_property_ids()));

-- unit_id, not id: phrased on the row's own column so it is also satisfiable
-- during INSERT ... RETURNING. That is the defect fixed in 20260730000700, and
-- it must survive this rewrite — 03_manager_scope_test.sql is what proves it.
drop policy if exists leases_select on public.leases;
create policy leases_select on public.leases
  for select to authenticated
  using (unit_id in (select public.my_unit_ids()));

drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or created_by = (select auth.uid())
    or id in (select public.my_leased_tenant_ids())
  );

drop policy if exists rent_dues_select on public.rent_dues;
create policy rent_dues_select on public.rent_dues
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists expected_payment_history_select on public.expected_payment_history;
create policy expected_payment_history_select on public.expected_payment_history
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists electricity_readings_select on public.electricity_readings;
create policy electricity_readings_select on public.electricity_readings
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists lease_charges_select on public.lease_charges;
create policy lease_charges_select on public.lease_charges
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists lease_parties_select on public.lease_parties;
create policy lease_parties_select on public.lease_parties
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

drop policy if exists deposit_entries_select on public.deposit_entries;
create policy deposit_entries_select on public.deposit_entries
  for select to authenticated
  using (lease_id in (select public.my_lease_ids()));

-- documents is polymorphic (ASSUMPTIONS 5.5): entity_id points at a property or
-- a tenant depending on entity_type, so the check branches on the type rather
-- than being one membership test.
drop policy if exists documents_select on public.documents;
create policy documents_select on public.documents
  for select to authenticated
  using (
    (entity_type = 'property' and entity_id in (select public.my_property_ids()))
    or (
      entity_type = 'tenant'
      and (
        (select public.has_portfolio_wide_read())
        or entity_id in (select public.my_leased_tenant_ids())
      )
    )
  );

drop policy if exists property_assignments_select on public.property_assignments;
create policy property_assignments_select on public.property_assignments
  for select to authenticated
  using ((select public.is_owner_admin()));

drop policy if exists audit_log_select on public.audit_log;
create policy audit_log_select on public.audit_log
  for select to authenticated
  using ((select public.is_owner_admin()));


-- -----------------------------------------------------------------------------
-- Indexes the new plans lean on.
--
-- property_assignments already has a (user_id, property_id) primary key, whose
-- leading column serves my_property_ids(). units(property_id) and
-- leases(unit_id) already exist. What was missing is a plain lease_id index on
-- the tables that are aggregated per lease: the existing composite indexes lead
-- with lease_id and so do serve the lookup, but the aggregates below scan whole
-- ranges, and a narrow index is the cheaper scan.
-- -----------------------------------------------------------------------------
create index if not exists rent_dues_lease_amount_idx
  on public.rent_dues (lease_id) include (amount);

create index if not exists payments_lease_amount_idx
  on public.payments (lease_id) include (amount);
