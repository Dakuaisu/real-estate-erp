-- =============================================================================
-- 20260730000200_rls.sql
-- Row-Level Security — the SOLE authorization layer (Build Spec Section 2 / 4).
--
-- There is no application-level permission check anywhere in this system. Every
-- table below has RLS enabled and no permissive fallback policy. If a policy is
-- missing for an operation, that operation is denied.
--
-- Role model (Section 4):
--   owner_admin      full read/write on everything; only role that manages users
--                    and property_assignments
--   accountant       full READ visibility of the whole portfolio; no writes
--                    (see ASSUMPTIONS.md — applied default, one policy to change)
--   property_manager scoped strictly to public.property_assignments; may log
--                    payments, set expected_payment_date, and add documents for
--                    assigned properties/tenants only
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Access helper functions.
--
-- These are SECURITY DEFINER on purpose: they must be able to read
-- public.profiles and public.property_assignments even though RLS on those
-- tables hides them from the calling user (a property_manager must not be able
-- to read the assignment mapping itself — Section 4). Making them SECURITY
-- DEFINER is also what keeps the policies below free of recursive RLS
-- evaluation.
--
-- Each one is STABLE with a pinned search_path, and leaks nothing beyond a
-- yes/no answer about the *calling* user's own access.
-- -----------------------------------------------------------------------------

create or replace function public.current_app_role()
returns app_role
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.role from public.profiles p where p.id = auth.uid();
$$;

create or replace function public.is_owner_admin()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(public.current_app_role() = 'owner_admin', false);
$$;

-- owner_admin and accountant both see the entire portfolio.
create or replace function public.has_portfolio_wide_read()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(public.current_app_role() in ('owner_admin', 'accountant'), false);
$$;

create or replace function public.can_access_property(p_property_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select case
    when p_property_id is null then false
    when public.has_portfolio_wide_read() then true
    when public.current_app_role() = 'property_manager' then exists (
      select 1
      from public.property_assignments pa
      where pa.user_id = auth.uid()
        and pa.property_id = p_property_id
    )
    else false
  end;
$$;

create or replace function public.can_access_unit(p_unit_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.units u
    where u.id = p_unit_id
      and public.can_access_property(u.property_id)
  );
$$;

create or replace function public.can_access_lease(p_lease_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.leases l
    join public.units u on u.id = l.unit_id
    where l.id = p_lease_id
      and public.can_access_property(u.property_id)
  );
$$;

-- A tenant is reachable if the caller can access any property the tenant holds
-- a lease on. Note: this deliberately includes ENDED leases, so arrears on a
-- moved-out tenant remain visible to the manager who has to chase them.
create or replace function public.can_access_tenant(p_tenant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select case
    when p_tenant_id is null then false
    when public.has_portfolio_wide_read() then true
    when public.current_app_role() = 'property_manager' then exists (
      select 1
      from public.leases l
      join public.units u on u.id = l.unit_id
      where l.tenant_id = p_tenant_id
        and public.can_access_property(u.property_id)
    )
    else false
  end;
$$;

-- Convenience for the UI: lets the client branch on role without exposing the
-- whole profiles table. Returns only the CALLER's role.
create or replace function public.my_role()
returns app_role
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select public.current_app_role();
$$;


-- -----------------------------------------------------------------------------
-- Enable RLS on every table. No exceptions.
-- -----------------------------------------------------------------------------
alter table public.profiles                enable row level security;
alter table public.properties              enable row level security;
alter table public.units                   enable row level security;
alter table public.tenants                 enable row level security;
alter table public.leases                  enable row level security;
alter table public.rent_dues               enable row level security;
alter table public.payments                enable row level security;
alter table public.expected_payment_history enable row level security;
alter table public.documents               enable row level security;
alter table public.property_assignments    enable row level security;
alter table public.audit_log               enable row level security;


-- -----------------------------------------------------------------------------
-- profiles
-- A user can always read their own row (needed to bootstrap the UI). Portfolio-
-- wide readers can read all of them (owner_admin manages users; accountant
-- needs actor names on payments). A property_manager sees only themselves.
-- -----------------------------------------------------------------------------
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated
  using (id = auth.uid() or public.has_portfolio_wide_read());

drop policy if exists profiles_insert on public.profiles;
create policy profiles_insert on public.profiles
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists profiles_delete on public.profiles;
create policy profiles_delete on public.profiles
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- properties  (master data: read scoped, writes owner_admin only)
-- -----------------------------------------------------------------------------
drop policy if exists properties_select on public.properties;
create policy properties_select on public.properties
  for select to authenticated
  using (public.can_access_property(id));

drop policy if exists properties_insert on public.properties;
create policy properties_insert on public.properties
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists properties_update on public.properties;
create policy properties_update on public.properties
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists properties_delete on public.properties;
create policy properties_delete on public.properties
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- units
-- -----------------------------------------------------------------------------
drop policy if exists units_select on public.units;
create policy units_select on public.units
  for select to authenticated
  using (public.can_access_property(property_id));

drop policy if exists units_insert on public.units;
create policy units_insert on public.units
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists units_update on public.units;
create policy units_update on public.units
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists units_delete on public.units;
create policy units_delete on public.units
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- tenants
-- -----------------------------------------------------------------------------
drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (public.can_access_tenant(id));

drop policy if exists tenants_insert on public.tenants;
create policy tenants_insert on public.tenants
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists tenants_update on public.tenants;
create policy tenants_update on public.tenants
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists tenants_delete on public.tenants;
create policy tenants_delete on public.tenants
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- leases
-- A property_manager may UPDATE a lease they can access, but RLS cannot express
-- column-level restrictions. The trigger
-- public.enforce_lease_update_column_scope() (see the triggers migration)
-- restricts property_manager updates to expected_payment_date only. That
-- trigger is part of the database enforcement layer, not application code.
-- -----------------------------------------------------------------------------
drop policy if exists leases_select on public.leases;
create policy leases_select on public.leases
  for select to authenticated
  using (public.can_access_lease(id));

drop policy if exists leases_insert on public.leases;
create policy leases_insert on public.leases
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists leases_update on public.leases;
create policy leases_update on public.leases
  for update to authenticated
  using (
    public.is_owner_admin()
    or (public.current_app_role() = 'property_manager' and public.can_access_lease(id))
  )
  with check (
    public.is_owner_admin()
    or (public.current_app_role() = 'property_manager' and public.can_access_unit(unit_id))
  );

drop policy if exists leases_delete on public.leases;
create policy leases_delete on public.leases
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- rent_dues  (generated by the scheduled job; owner_admin may add/correct)
-- -----------------------------------------------------------------------------
drop policy if exists rent_dues_select on public.rent_dues;
create policy rent_dues_select on public.rent_dues
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists rent_dues_insert on public.rent_dues;
create policy rent_dues_insert on public.rent_dues
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists rent_dues_update on public.rent_dues;
create policy rent_dues_update on public.rent_dues
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists rent_dues_delete on public.rent_dues;
create policy rent_dues_delete on public.rent_dues
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- payments
-- Inserts are forced to stamp logged_by = auth.uid(), so a manager cannot log a
-- payment as somebody else. Corrections are owner_admin-only (audit integrity).
-- -----------------------------------------------------------------------------
drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists payments_insert on public.payments;
create policy payments_insert on public.payments
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
    and logged_by = auth.uid()
  );

drop policy if exists payments_update on public.payments;
create policy payments_update on public.payments
  for update to authenticated
  using (public.is_owner_admin())
  with check (public.is_owner_admin());

drop policy if exists payments_delete on public.payments;
create policy payments_delete on public.payments
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- expected_payment_history
-- Read-only for everyone who can see the lease. Deliberately NO insert/update/
-- delete policy: rows are only ever written by SECURITY DEFINER database code
-- (balance-cleared trigger, nightly resolution job) — Section 5.
-- -----------------------------------------------------------------------------
drop policy if exists expected_payment_history_select on public.expected_payment_history;
create policy expected_payment_history_select on public.expected_payment_history
  for select to authenticated
  using (public.can_access_lease(lease_id));


-- -----------------------------------------------------------------------------
-- documents  (polymorphic: entity_type + entity_id)
-- -----------------------------------------------------------------------------
drop policy if exists documents_select on public.documents;
create policy documents_select on public.documents
  for select to authenticated
  using (
    case entity_type
      when 'property' then public.can_access_property(entity_id)
      when 'tenant'   then public.can_access_tenant(entity_id)
      else false
    end
  );

drop policy if exists documents_insert on public.documents;
create policy documents_insert on public.documents
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and uploaded_by = auth.uid()
    and case entity_type
      when 'property' then public.can_access_property(entity_id)
      when 'tenant'   then public.can_access_tenant(entity_id)
      else false
    end
  );

drop policy if exists documents_delete on public.documents;
create policy documents_delete on public.documents
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- property_assignments — owner_admin only, including SELECT.
-- Property managers must not be able to read the mapping (Section 4). Their own
-- access is resolved through the SECURITY DEFINER helpers above instead.
-- -----------------------------------------------------------------------------
drop policy if exists property_assignments_select on public.property_assignments;
create policy property_assignments_select on public.property_assignments
  for select to authenticated
  using (public.is_owner_admin());

drop policy if exists property_assignments_insert on public.property_assignments;
create policy property_assignments_insert on public.property_assignments
  for insert to authenticated
  with check (public.is_owner_admin());

drop policy if exists property_assignments_delete on public.property_assignments;
create policy property_assignments_delete on public.property_assignments
  for delete to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- audit_log — owner_admin read only. No insert policy: rows come from triggers.
-- -----------------------------------------------------------------------------
drop policy if exists audit_log_select on public.audit_log;
create policy audit_log_select on public.audit_log
  for select to authenticated
  using (public.is_owner_admin());


-- -----------------------------------------------------------------------------
-- Grants.
--
-- RLS only filters rows the SQL-level grant already allows, so the grants have
-- to be right too. All three PostgREST roles are handled explicitly here:
--
--   anon           nothing at all — there is no public data in this app
--   authenticated  full table access, filtered by the policies above
--   service_role   full table access, and it BYPASSES RLS by design. This is the
--                  role behind SUPABASE_SECRET_KEY, used by the staff-account
--                  Server Actions, the Drive folder write-back in the upload
--                  route, and scripts/seed-local-users.mjs
--
-- service_role is granted explicitly rather than left to Supabase's default
-- privileges. Relying on those made this migration non-self-contained: on an
-- instance where they are absent or have been tightened, every service-key call
-- fails with "permission denied for table profiles" even though nothing in the
-- migration looks wrong. Granting all three roles here removes that dependency.
--
-- NOTE: these are point-in-time grants over the tables that exist now. A table
-- added by a LATER migration must carry its own grants, or re-run this block.
--
-- Wrapped in role-existence checks so these migrations also run on a plain
-- Postgres instance (used by the SQL test harness).
-- -----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on all tables in schema public from anon';
    execute 'revoke all on all functions in schema public from anon';
    execute 'revoke all on all sequences in schema public from anon';
  end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant usage on schema public to authenticated';
    execute 'grant select, insert, update, delete on all tables in schema public to authenticated';
    execute 'grant usage, select on all sequences in schema public to authenticated';
    -- Helper functions are safe to expose: they answer only about the caller.
    execute 'grant execute on function public.my_role() to authenticated';
    execute 'grant execute on function public.current_app_role() to authenticated';
    execute 'grant execute on function public.is_owner_admin() to authenticated';
    execute 'grant execute on function public.has_portfolio_wide_read() to authenticated';
    execute 'grant execute on function public.can_access_property(uuid) to authenticated';
    execute 'grant execute on function public.can_access_unit(uuid) to authenticated';
    execute 'grant execute on function public.can_access_lease(uuid) to authenticated';
    execute 'grant execute on function public.can_access_tenant(uuid) to authenticated';
  end if;

  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant usage on schema public to service_role';
    execute 'grant select, insert, update, delete on all tables in schema public to service_role';
    execute 'grant usage, select on all sequences in schema public to service_role';
    -- The access helpers are meaningless for service_role (it has no auth.uid()),
    -- but granting them keeps admin tooling from tripping over a missing EXECUTE.
    execute 'grant execute on function public.my_role() to service_role';
    execute 'grant execute on function public.current_app_role() to service_role';
    execute 'grant execute on function public.is_owner_admin() to service_role';
    execute 'grant execute on function public.has_portfolio_wide_read() to service_role';
    execute 'grant execute on function public.can_access_property(uuid) to service_role';
    execute 'grant execute on function public.can_access_unit(uuid) to service_role';
    execute 'grant execute on function public.can_access_lease(uuid) to service_role';
    execute 'grant execute on function public.can_access_tenant(uuid) to service_role';
  end if;
end $$;
