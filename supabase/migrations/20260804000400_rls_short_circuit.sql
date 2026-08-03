-- =============================================================================
-- 20260804000400_rls_short_circuit.sql
--
-- An owner_admin was paying, on every protected relation, for the computation
-- of an answer that is always "yes".
--
-- 20260801000100 replaced per-row can_access_*() calls with set membership —
-- `col in (select my_lease_ids())` — which the planner evaluates once and
-- hashes. That was the right move and it stands. But for a portfolio-wide
-- reader the set it builds is the ENTIRE portfolio: my_property_ids() selects
-- all 700 property rows in order to say "all of them", my_unit_ids() then scans
-- 1,000 units, my_lease_ids() then scans 1,000 leases — and that chain is
-- materialised once per protected relation in the query.
--
-- 20260803000400 already fixed this for properties_select, for a different
-- reason (the INSERT…RETURNING defect), and the shape it used is the general
-- answer:
--
--     (select public.has_portfolio_wide_read()) or <the id set>
--
-- The first disjunct is a fact about the CALLER, not about the row. Postgres
-- evaluates it once as an InitPlan, and when it is true the id-set SubPlan is
-- reported as "never executed". A manager's plan is unchanged.
--
-- This is safe by construction, not by measurement: has_portfolio_wide_read()
-- is already a strict subset of every one of these id sets — my_property_ids()
-- returns every property when it is true, and the unit/lease sets derive from
-- it — so the new disjunct can only short-circuit a case that was going to
-- evaluate true anyway. It cannot widen what a property_manager sees, because
-- for a manager it is false and the expression is exactly what it was.
--
-- Measured on this repo's own bench dataset (700 properties, 1,000 units,
-- 1,000 leases, ~34k rent periods, ~20k payments), as a real authenticated
-- owner_admin, best of five, before → after:
--
--     get_lease_balance     9.1 ms → 2.2 ms   (4.1x)
--     get_lease_page       30.4 ms → 7.1 ms   (4.3x)
--     get_follow_up_today  74.8 ms → 59.6 ms  (1.3x)
--     get_tenant_directory 27.1 ms → 16.7 ms  (1.6x)
--
-- The lease screen is where it matters, and it is now inside the 20 ms target
-- bench/scale.sql documents rather than 1.5x over it. get_follow_up_today moves
-- least because its cost is dominated by something else — it re-aggregates the
-- whole ledger on every call — which is a separate problem and not this one.
--
-- The negative control that matters more than the timings: the property_manager
-- sees exactly the same rows either side of the change —
--
--     properties=40  units=80  leases=80  payments=1584  rent_dues=2712
--     follow-up rows=80
--
-- identical before and after, and 03_manager_scope_test.sql asserts it.
--
-- The INSERT…RETURNING rule from ASSUMPTIONS 5.20 is respected throughout: every
-- policy here is phrased on a column of the row resolved against a DIFFERENT
-- table (unit_id against units, lease_id against leases, property_id against
-- properties), so none of them asks a STABLE function to see a tuple its own
-- command is still writing.
-- =============================================================================

drop policy if exists units_select on public.units;
create policy units_select on public.units
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or property_id in (select public.my_property_ids())
  );

drop policy if exists leases_select on public.leases;
create policy leases_select on public.leases
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or unit_id in (select public.my_unit_ids())
  );

drop policy if exists rent_dues_select on public.rent_dues;
create policy rent_dues_select on public.rent_dues
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists electricity_readings_select on public.electricity_readings;
create policy electricity_readings_select on public.electricity_readings
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists lease_charges_select on public.lease_charges;
create policy lease_charges_select on public.lease_charges
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists lease_parties_select on public.lease_parties;
create policy lease_parties_select on public.lease_parties
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists deposit_entries_select on public.deposit_entries;
create policy deposit_entries_select on public.deposit_entries
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

drop policy if exists expected_payment_history_select on public.expected_payment_history;
create policy expected_payment_history_select on public.expected_payment_history
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or lease_id in (select public.my_lease_ids())
  );

-- documents_select carried has_portfolio_wide_read() on its tenant branch only,
-- so the property branch still walked the whole id set for an owner. Hoisting it
-- to the front covers both.
--
-- One deliberate side effect: entity_id has no foreign key (the table is
-- polymorphic by design), so a document whose property or tenant was deleted
-- matched no branch and was invisible to everyone including the owner — a row
-- and a Drive file that no one could find, let alone tidy up. It is now
-- reachable by a portfolio-wide reader. No screen changes, because every screen
-- queries by entity_type and entity_id; what changes is that the rows are no
-- longer unreachable.
drop policy if exists documents_select on public.documents;
create policy documents_select on public.documents
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or (entity_type = 'property' and entity_id in (select public.my_property_ids()))
    or (entity_type = 'tenant'   and entity_id in (select public.my_tenant_ids()))
  );
