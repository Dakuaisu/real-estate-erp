-- =============================================================================
-- Two gaps around tenants a manager can see but cannot act on.
--
-- 20260730000700 gave a property manager the right to create a tenant, and gave
-- the creator visibility of the row through `created_by = auth.uid()`. That
-- stopped at the tenant row. Everything hanging off a tenant still resolved
-- access through can_access_tenant(), which for a manager means "has a lease on
-- one of my properties" and nothing else.
--
-- So the workflow the app actually offers — add the tenant, upload their ID
-- proof, then create the lease — failed in the middle. Measured:
--
--     manager creates a tenant, and can see it   : true
--     upload a document for that tenant          : REFUSED (42501)
--     the same upload once a lease exists        : accepted
--
-- The refusal arrives after the file has reached Google Drive, because the
-- upload route checks the tenant is visible (it is), uploads, and only then
-- writes the documents row. The route takes the file back out of Drive rather
-- than leaving an invisible orphan, so nothing is left behind — but the manager
-- waited for an upload to be told they are not allowed.
--
-- The second gap is the other direction. A prospective tenant entered by the
-- office, not yet leased to anyone, was invisible to every manager, so the
-- manager creating their lease could not pick them from the dropdown and would
-- have made a second record of the same person. Confirmed: such a tenant showed
-- as invisible, and the manager's dropdown offered exactly one name — their own.
--
-- Your call on 1 August: a manager also sees tenants nobody has leased yet.
-- That is precisely the prospective-tenant case. A tenant leasing another
-- manager's building stays hidden, so the line the spec draws between managers
-- is where it was.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Tenants that have never been leased to anyone.
--
-- Phrased against `leases`, not against `tenants`. "Has no lease" could equally
-- be written as a NOT EXISTS over tenants, and that would read more naturally —
-- but it would make the helper read the table its policy guards, which is
-- unsatisfiable during INSERT ... RETURNING and is the defect that has now
-- shipped twice (5.20). leases.tenant_id is NOT NULL, so `not in` is safe here.
-- ---------------------------------------------------------------------------
create or replace function public.leased_tenant_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select distinct l.tenant_id from public.leases l;
$$;

comment on function public.leased_tenant_ids() is
  'Every tenant id that appears on any lease, ignoring RLS. Used to identify tenants nobody has leased yet, which every manager may see so that a prospective tenant is not entered twice.';

revoke all on function public.leased_tenant_ids() from public;
grant execute on function public.leased_tenant_ids() to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- One definition of "tenants this person deals with", used by the tenant list
-- and by their documents, so the two cannot drift apart again.
-- ---------------------------------------------------------------------------
create or replace function public.my_tenant_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  -- Tenants leasing a property the caller can reach.
  select public.my_leased_tenant_ids()
  union
  -- Tenants the caller entered. Reads tenants, but only ever as one branch of a
  -- union in a policy that also passes on created_by directly, so a row being
  -- inserted is never judged by this.
  select t.id from public.tenants t where t.created_by = (select auth.uid())
  union
  -- Nobody's tenant yet: a prospective tenant the office has entered.
  select t.id from public.tenants t
  where t.id not in (select public.leased_tenant_ids());
$$;

comment on function public.my_tenant_ids() is
  'Tenants the caller deals with: leasing their properties, entered by them, or not yet leased to anyone. Whole-portfolio readers bypass this — the policies check that first.';

revoke all on function public.my_tenant_ids() from public;
grant execute on function public.my_tenant_ids() to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- The tenant list. created_by stays as its own branch, phrased on the row's own
-- column, because that is what makes INSERT ... RETURNING work for a manager
-- creating a tenant (2.2) and it must not depend on a helper that reads tenants.
-- ---------------------------------------------------------------------------
drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or created_by = (select auth.uid())
    or id in (select public.my_tenant_ids())
  );

-- ---------------------------------------------------------------------------
-- Documents follow the tenant, which is the whole point of the fix: whoever may
-- see the tenant may see and add their paperwork.
-- ---------------------------------------------------------------------------
drop policy if exists documents_select on public.documents;
create policy documents_select on public.documents
  for select to authenticated
  using (
    (entity_type = 'property' and entity_id in (select public.my_property_ids()))
    or (
      entity_type = 'tenant'
      and (
        (select public.has_portfolio_wide_read())
        or entity_id in (select public.my_tenant_ids())
      )
    )
  );

drop policy if exists documents_insert on public.documents;
create policy documents_insert on public.documents
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and uploaded_by = (select auth.uid())
    and case entity_type
      when 'property' then public.can_access_property(entity_id)
      when 'tenant'   then (
        (select public.has_portfolio_wide_read())
        or entity_id in (select public.my_tenant_ids())
      )
      else false
    end
  );

-- documents_delete and documents_update are deliberately NOT widened here. The
-- right to add a tenant's ID proof is not the right to remove somebody else's,
-- and deletion is where a mistake cannot be undone.
--
-- can_access_tenant() is also left alone. It still gates tenants_update, so
-- being able to see and place a prospective tenant does not carry the right to
-- edit the office's record of them.
