-- =============================================================================
-- Creating a property was refused. Same defect as the lease one, in my own
-- performance rewrite, three lines below a comment explaining it.
--
-- 20260801000100 phrased the policy as:
--
--     using (id in (select public.my_property_ids()))
--
-- and my_property_ids(), for an owner or accountant, is
-- `select p.id from public.properties p where has_portfolio_wide_read()`.
-- It reads the table it is guarding.
--
-- That is unsatisfiable during INSERT ... RETURNING. The helper is STABLE, so it
-- runs against the snapshot at the start of the command and cannot see the tuple
-- that same command is writing. The row is inserted, the WITH CHECK on
-- properties_insert passes, and then the SELECT policy is applied to what
-- RETURNING is about to hand back and finds the new id absent from its own set:
--
--     ERROR:  new row violates row-level security policy for table "properties"
--
-- which the app renders as "You do not have permission to do that." Reproduced:
-- a plain INSERT is accepted, the same INSERT with RETURNING is refused, and the
-- app always uses RETURNING because it needs the id to create the Drive folder.
--
-- The same rewrite got units and leases right — `property_id in (...)`,
-- `unit_id in (...)`, phrased on a column of the row itself, resolved against a
-- DIFFERENT table — and 20260730000700 is entirely about this. Properties were
-- the one table where the id-set names the table it protects, and nothing caught
-- it because no test inserted a property with RETURNING. There is one now, over
-- every table the app writes to.
--
-- The fix is to answer the question without reading the table. Whole-portfolio
-- readers are a role check that touches nothing; everyone else is a lookup in
-- property_assignments. Both branches are independent of `properties`, so a row
-- that does not exist yet is judged on the same terms as one that does.
--
-- It is also cheaper. The old shape made an owner enumerate every property to
-- decide whether a property was in the set of all properties; the InitPlan below
-- answers it once, as a boolean, and never scans anything.
-- =============================================================================

-- Assignments only. my_property_ids() keeps its existing shape because units and
-- leases resolve through it against other tables, where reading properties is
-- exactly right.
create or replace function public.my_assigned_property_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select pa.property_id
  from public.property_assignments pa
  where pa.user_id = (select auth.uid());
$$;

comment on function public.my_assigned_property_ids() is
  'Property ids explicitly assigned to the caller. Reads property_assignments and nothing else, so it stays answerable while public.properties is being written to.';

revoke all on function public.my_assigned_property_ids() from public;
grant execute on function public.my_assigned_property_ids() to authenticated, service_role;

drop policy if exists properties_select on public.properties;
create policy properties_select on public.properties
  for select to authenticated
  using (
    -- An owner or accountant reads the whole portfolio, which is a fact about
    -- the caller rather than about the row, and needs no table at all.
    (select public.has_portfolio_wide_read())
    -- A property manager reads what they are assigned. A manager cannot create
    -- a property (properties_insert requires is_owner_admin), so this branch is
    -- never the one deciding a RETURNING — but it is phrased against
    -- property_assignments regardless, so it would survive if that changed.
    or id in (select public.my_assigned_property_ids())
  );
