-- =============================================================================
-- 20260730000700_lease_visibility_and_manager_scope.sql
--
-- Two changes, both to the authorization layer:
--
--   1. A DEFECT FIX. Creating a lease failed for every role, including
--      owner_admin, with "new row violates row-level security policy".
--   2. A SCOPE CHANGE. property_manager now has full control of the properties
--      assigned to them: units, tenants, leases and lease terms.
--
-- -----------------------------------------------------------------------------
-- 1. Why lease creation was refused for everybody
--
-- The old policy was:
--
--     create policy leases_select on public.leases
--       for select using (public.can_access_lease(id));
--
-- and can_access_lease() answers by LOOKING THE LEASE UP IN public.leases:
--
--     select exists (select 1 from public.leases l
--                    join public.units u on u.id = l.unit_id
--                    where l.id = p_lease_id and can_access_property(u.property_id));
--
-- That is fine for a row that already exists. It is unsatisfiable for a row
-- being inserted. Postgres applies the SELECT policy to the new row when the
-- statement has a RETURNING clause, and under MVCC a tuple written by command N
-- is not visible to a query running inside command N. can_access_lease() is
-- STABLE, so it runs on the statement's snapshot, finds nothing, and returns
-- false — no matter who the caller is or what they are allowed to do.
--
-- The app hits this on every lease creation because PostgREST appends RETURNING
-- whenever the client asks for the inserted row, which .insert().select('id')
-- does. The INSERT policy passed; the RETURNING then failed, and the error
-- surfaced as a permission problem.
--
-- Reproduced before fixing, as owner_admin with is_owner_admin() = true:
--     insert ... ;                  -- OK
--     insert ... returning id;      -- 42501 new row violates RLS policy
--
-- The fix is to phrase the policy in terms of the row's OWN column instead of a
-- self-lookup. can_access_unit(unit_id) is exactly equivalent for existing rows
-- — can_access_lease(id) expands to can_access_property(unit.property_id), which
-- is what can_access_unit(unit_id) evaluates — and it is also correct for a row
-- that is still being written, because unit_id is present in the new tuple.
--
-- Checked every other SELECT policy for the same shape while I was here.
-- leases_select was the only self-referential one: rent_dues, payments and
-- expected_payment_history reach can_access_lease() through their own lease_id
-- column (a different table, already committed), units uses its own
-- property_id, and can_access_property() reads property_assignments rather than
-- properties. Those are all safe.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- tenants.created_by
--
-- Needed by the scope change below. A manager who adds a tenant has to be able
-- to see that tenant, and can_access_tenant() only recognises tenants who
-- already hold a lease on one of their properties — which a brand-new tenant, by
-- definition, does not. Recording who created the row closes that gap without
-- widening anyone's view of the rest of the portfolio.
--
-- Defaulted to auth.uid() rather than set by the application: the value is then
-- correct however the row arrives, and cannot be spoofed by a client that sends
-- its own created_by, because the INSERT policy below requires it to match.
-- Service-role inserts (seed scripts) have no auth.uid() and get NULL, which is
-- the honest answer for "created by a script, not a person".
-- -----------------------------------------------------------------------------
alter table public.tenants
  add column if not exists created_by uuid references public.profiles (id) on delete set null;

alter table public.tenants
  alter column created_by set default auth.uid();

create index if not exists tenants_created_by_idx on public.tenants (created_by);

comment on column public.tenants.created_by is
  'Staff member who added this tenant. Lets a property_manager see a tenant they just created, before any lease links that tenant to one of their properties.';


-- -----------------------------------------------------------------------------
-- leases — the defect fix, plus manager scope on insert and update
-- -----------------------------------------------------------------------------
drop policy if exists leases_select on public.leases;
create policy leases_select on public.leases
  for select to authenticated
  using (public.can_access_unit(unit_id));

drop policy if exists leases_insert on public.leases;
create policy leases_insert on public.leases
  for insert to authenticated
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_unit(unit_id)
    )
  );

-- Phrased on unit_id for the same reason as leases_select: it keeps UPDATE ...
-- RETURNING working and avoids a second lookup per row.
drop policy if exists leases_update on public.leases;
create policy leases_update on public.leases
  for update to authenticated
  using (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_unit(unit_id)
    )
  )
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_unit(unit_id)
    )
  );


-- -----------------------------------------------------------------------------
-- units — a manager may add and rename units in their own properties
-- -----------------------------------------------------------------------------
drop policy if exists units_insert on public.units;
create policy units_insert on public.units
  for insert to authenticated
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_property(property_id)
    )
  );

drop policy if exists units_update on public.units;
create policy units_update on public.units
  for update to authenticated
  using (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_property(property_id)
    )
  )
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_property(property_id)
    )
  );

-- Deleting a unit stays owner_admin-only: units_delete is unchanged.


-- -----------------------------------------------------------------------------
-- tenants — a manager may add tenants, and edit the ones they can see
--
-- SELECT gains two disjuncts. has_portfolio_wide_read() is pulled to the front
-- because it is the cheap answer for owner_admin and accountant, and
-- created_by = auth.uid() is evaluated against the row's own column so it also
-- holds during INSERT ... RETURNING — the same property that makes the lease fix
-- above work.
-- -----------------------------------------------------------------------------
drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (
    public.has_portfolio_wide_read()
    or created_by = auth.uid()
    or public.can_access_tenant(id)
  );

drop policy if exists tenants_insert on public.tenants;
create policy tenants_insert on public.tenants
  for insert to authenticated
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and created_by = auth.uid()
    )
  );

drop policy if exists tenants_update on public.tenants;
create policy tenants_update on public.tenants
  for update to authenticated
  using (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and (created_by = auth.uid() or public.can_access_tenant(id))
    )
  )
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and (created_by = auth.uid() or public.can_access_tenant(id))
    )
  );

-- Deleting a tenant stays owner_admin-only: tenants_delete is unchanged.


-- -----------------------------------------------------------------------------
-- The lease column-scope trigger, relaxed to match the new scope.
--
-- A property_manager was previously restricted to expected_payment_date and
-- nothing else. They now own the commercial terms of leases on their own
-- properties, so rent_amount, due_day, deposit, escalation_terms, the
-- electricity rate and status are all theirs to change.
--
-- unit_id and tenant_id stay locked. Re-pointing an existing lease at a
-- different unit or a different person is not an edit, it is data surgery: it
-- silently rewrites the history of two other records, and every payment,
-- rent due and meter reading already hanging off the lease moves with it. The
-- supported way to do that is to end the lease and create a new one, which
-- leaves both stories intact. id and created_at stay locked for the same reason.
--
-- Still database-level enforcement, not an application permission check: RLS has
-- no column granularity, and Postgres column privileges are per database role
-- while every app user shares `authenticated`.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_lease_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app_role := public.current_app_role();
begin
  -- No JWT: pg_cron and SECURITY DEFINER database jobs are unrestricted.
  if auth.uid() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    return new;
  end if;

  if v_role = 'property_manager' then
    if new.id is distinct from old.id
       or new.created_at is distinct from old.created_at
    then
      raise exception 'A lease record cannot be re-identified'
        using errcode = '42501';
    end if;

    if new.unit_id is distinct from old.unit_id
       or new.tenant_id is distinct from old.tenant_id
    then
      raise exception
        'A lease cannot be moved to a different unit or tenant. End this lease and create a new one instead'
        using errcode = '42501';
    end if;

    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;
