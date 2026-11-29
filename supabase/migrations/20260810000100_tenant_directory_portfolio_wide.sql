-- =============================================================================
-- 20260810000100_tenant_directory_portfolio_wide.sql
--
-- Owner decision, 10 August: a property manager may see EVERY tenant, and may
-- attach any of them to a unit on a property they are assigned to. A tenant is
-- expected to hold agreements on several properties, under different managers.
--
-- What was in the way. my_tenant_ids() answers "tenants I deal with" as
--     leases one of my properties  ∪  I entered them  ∪  nobody has leased them
-- so a tenant whose only agreement is on another manager's building was
-- invisible, and leases_insert (20260808000500_audit_fixes_2.sql:62-72) refused
-- to attach them. Both were correct under the old rule and are wrong under this
-- one.
--
-- WHAT CHANGES — exactly two policies:
--   tenants_select   every non-revoked staff member sees every tenant row.
--   leases_insert    the tenant clause is dropped; the UNIT clause stays.
--
-- WHAT DELIBERATELY DOES NOT CHANGE, and why this migration is written the
-- narrow way instead of simply widening my_tenant_ids():
--
--   my_tenant_ids() is also the predicate behind documents_select,
--   documents_insert and documents_update for entity_type = 'tenant'
--   (20260803000500_tenant_reach.sql:117,132; 20260804000300_documents_update.sql:78,89;
--   20260804000400_rls_short_circuit.sql:150). Widening it would hand every
--   manager read AND upload on every tenant's ID proofs — the exposure named in
--   the reproduction at 20260808000500_audit_fixes_2.sql:44-46. The owner's
--   decision was name and contact, not identity documents. So my_tenant_ids()
--   is left byte-identical and tenants_select stops using it.
--
--   tenants_update stays on `created_by = auth.uid() or can_access_tenant(id)`
--   (20260730000700:187-203). Visible, but read-only until you actually hold one
--   of their agreements.
--
-- THE ACCEPTED CONSEQUENCE, stated plainly because it is a real loss.
-- 20260808000500 added the tenant clause to leases_insert to close a reproduced
-- escalation: a manager creates an empty unit on their own property, attaches a
-- tenant who leases elsewhere, and thereby gains can_access_tenant() = true —
-- which carries tenant UPDATE and document read/insert/update. Dropping the
-- clause reopens exactly that path, and it is permanent: leases_delete is
-- owner_admin only, and my_leased_tenant_ids() counts ENDED leases
-- (20260801000100_rls_performance.sql:122-133), so ending the sham agreement
-- does not take the access back.
--
-- That is not a defect of this migration; it is the requirement. "A manager may
-- attach any tenant to their own unit" and "a manager cannot reach a tenant they
-- have not been given" cannot both hold. What remains is the trace: the lease
-- INSERT writes an audit_log row naming the actor, so the act is attributable
-- even though it is not preventable. Recorded in ASSUMPTIONS 2.8.
--
-- THE HONESTY PROBLEM this migration also has to solve. get_tenant_directory()
-- and get_tenant_page() are SECURITY INVOKER, so their joins over leases/units/
-- properties stay RLS-scoped — which is right. But it means a tenant leasing
-- only elsewhere comes back with lease_count = 0 and total_outstanding = 0, and
-- the screens would draw that as "No lease yet" and a settled balance. On a
-- collections tool that is a false statement, not a partial one, and it is the
-- failure ASSUMPTIONS 6.11 exists to stop. Both functions therefore also return
-- hidden_lease_count, and the UI branches on it.
--
-- It is a COUNT, not a boolean, because the owner's requirement is precisely the
-- case a boolean cannot express: a tenant with one agreement here and one on
-- another manager's property has lease_count > 0, so "has hidden leases" would
-- read false while the balance shown is short by the other manager's arrears.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. tenants_select — the whole directory, to every member of staff.
--
-- The predicate resolves through current_actor() (20260804000700:56-67), which
-- is NULL for a revoked profile. NOT `auth.uid() is not null`: that would pass
-- for a banned-but-not-yet-expired token and is the one shape that quietly
-- undoes 20260804000700. 02_rls_test.sql:397-398 and :1007 are the assertions
-- that catch it.
--
-- has_portfolio_wide_read() is kept as the first disjunct purely for the
-- InitPlan short-circuit documented in 20260804000400_rls_short_circuit.sql:19-30
-- — it is now logically redundant, since anyone it admits also has a
-- current_actor(), but it keeps the owner/accountant path off the second call.
--
-- Note what this policy no longer does: it does not read public.tenants. The
-- old `created_by = ...` and `id in (select my_tenant_ids())` branches both did,
-- and my_tenant_ids()'s comment at 20260803000500:74-76 exists entirely to
-- explain why that was survivable during INSERT ... RETURNING (ASSUMPTIONS 5.20).
-- That hazard is now gone from this policy altogether.
-- -----------------------------------------------------------------------------
drop policy if exists tenants_select on public.tenants;
create policy tenants_select on public.tenants
  for select to authenticated
  using (
    (select public.has_portfolio_wide_read())
    or (select public.current_actor()) is not null
  );


-- -----------------------------------------------------------------------------
-- 2. leases_insert — any tenant, on a unit you can reach.
--
-- can_access_unit(unit_id) is untouched and is now the only scope this policy
-- enforces. 03_manager_scope_test.sql's "pm1 cannot create a lease on another
-- property's unit" becomes the sole assertion proving that half still bites.
-- -----------------------------------------------------------------------------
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


-- -----------------------------------------------------------------------------
-- 3. tenant_lease_totals() — how many agreements each tenant really has.
--
-- SECURITY DEFINER and deliberately RLS-blind: the whole point is to count the
-- rows the caller cannot see. Returns a set so the directory can join once
-- rather than call per row — get_tenant_directory() renders up to 1000 tenants.
--
-- Gated on current_actor() so a revoked user gets nothing, and so this cannot
-- become a way to ask questions about the portfolio without a live profile. It
-- discloses a per-tenant agreement COUNT and nothing else — no property, no
-- unit, no amount, no dates. That is the minimum needed to stop the UI making a
-- false statement, which is why it is not simply `select count(*) from leases`.
--
-- Contrast leased_tenant_ids() and my_leased_tenant_ids(), both revoked from
-- authenticated at 20260804000700:191-221 because they enumerated tenant UUIDs
-- and a portfolio head count. This one is keyed BY tenant id — you must already
-- be able to name the tenant, and after this migration every staff member can.
-- -----------------------------------------------------------------------------
create or replace function public.tenant_lease_totals()
returns table (tenant_id uuid, total_leases int)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select l.tenant_id, count(*)::int
  from public.leases l
  where (select public.current_actor()) is not null
  group by l.tenant_id;
$$;

comment on function public.tenant_lease_totals() is
  'Agreement count per tenant, ignoring RLS, for staff only. Lets the tenant screens say "leases you cannot see" instead of drawing an RLS-filtered zero as "no leases". Discloses a count and nothing else.';

revoke all on function public.tenant_lease_totals() from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.tenant_lease_totals() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.tenant_lease_totals() to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.tenant_lease_totals() to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- 3b. is_my_tenant() — the document boundary, askable from the app.
--
-- src/app/api/documents/upload/route.ts authorises by reading the entity row
-- through RLS and treating a hit as permission. For a tenant that read was
-- tenants_select, which step 1 just opened to the whole portfolio — so without
-- this the route would let a manager reach ensureEntityFolder() for any tenant,
-- CREATE a Drive folder in the shared vault, upload the file, and only then be
-- refused by documents_insert. The file is deleted on that path; the folder is
-- not, because the write-back is skipped by the early return. That is verbatim
-- the hazard the route's own comment at :97-112 records as already fixed.
--
-- It delegates to my_tenant_ids() rather than restating the rule, so it cannot
-- drift from documents_insert the way 20260803000500:60-62 warns about. It is
-- NOT can_access_tenant(): that answers "leases somewhere I can reach", which is
-- false for a prospect the office has just entered, and would break the
-- add-tenant-then-upload-ID workflow 20260803000500 exists to make work.
-- -----------------------------------------------------------------------------
create or replace function public.is_my_tenant(p_tenant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(p_tenant_id in (select public.my_tenant_ids()), false);
$$;

comment on function public.is_my_tenant(uuid) is
  'Whether this tenant is one the caller deals with — the same set my_tenant_ids() defines and the document policies use. Exposed so the upload route can refuse before anything reaches Google Drive.';

revoke all on function public.is_my_tenant(uuid) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.is_my_tenant(uuid) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.is_my_tenant(uuid) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.is_my_tenant(uuid) to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- 4. get_tenant_directory() — one new column, hidden_lease_count.
--
-- DROP before CREATE: adding a column changes the return type, and
-- `create or replace` cannot do that (42P13). The grants go with the dropped
-- function and are restored below — this is the step that is easy to miss and
-- the screen fails with 42501 the moment it is.
--
-- hidden = total - visible, floored at zero. `visible` is the same
-- count(lt.lease_id) the row already reported, so the two can never disagree.
-- -----------------------------------------------------------------------------
drop function if exists public.get_tenant_directory();

create or replace function public.get_tenant_directory()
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
  hidden_lease_count integer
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
  ),
  totals as (
    select * from public.tenant_lease_totals()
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
         coalesce(sum(lt.outstanding), 0)::numeric(14, 2),
         greatest(coalesce(max(tot.total_leases), 0) - count(lt.lease_id), 0)::int
  from public.tenants t
  left join lease_totals lt on lt.tenant_id = t.id
  left join totals tot      on tot.tenant_id = t.id
  group by t.id, t.name, t.phone, t.email, t.drive_folder_id, t.created_at
  order by t.name asc;
$$;

comment on function public.get_tenant_directory() is
  'The tenant list in one call: contact details, per-tenant lease counts, the properties they are on, and what they owe — all RLS-scoped — plus hidden_lease_count, the agreements the caller cannot see, so the screen never draws a filtered zero as a settled balance.';


-- -----------------------------------------------------------------------------
-- 5. get_tenant_page() — the same signal on the detail screen.
--
-- Returns jsonb, so adding a key needs no drop. The 'leases' array stays
-- RLS-scoped exactly as before; only the new sibling key is added.
-- -----------------------------------------------------------------------------
create or replace function public.get_tenant_page(p_tenant_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with t as (
    select * from public.tenants where id = p_tenant_id
  ),
  tenant_leases as (
    select l.id, l.rent_amount, l.due_day, l.status, l.expected_payment_date,
           l.start_date, l.end_date,
           u.label as unit_label,
           pr.id as property_id, pr.name as property_name
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    where l.tenant_id = p_tenant_id
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd
    where rd.lease_id in (select id from tenant_leases)
    group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm
    where pm.lease_id in (select id from tenant_leases)
    group by pm.lease_id
  )
  select case when t.id is null then null else jsonb_build_object(
    'tenant', jsonb_build_object(
      'id', t.id, 'name', t.name, 'phone', t.phone, 'email', t.email,
      'drive_folder_id', t.drive_folder_id, 'created_by', t.created_by,
      'created_at', t.created_at
    ),
    -- Agreements on properties this caller does not manage. The screen uses it
    -- to avoid labelling a partial sum "Owed across all leases", and to avoid
    -- telling a manager a tenant has no agreements when they have three.
    'hidden_lease_count', greatest(
      coalesce((select tot.total_leases
                from public.tenant_lease_totals() tot
                where tot.tenant_id = p_tenant_id), 0)
      - (select count(*) from tenant_leases), 0),
    'leases', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', tl.id,
               'rent_amount', tl.rent_amount,
               'due_day', tl.due_day,
               'status', tl.status,
               'expected_payment_date', tl.expected_payment_date,
               'start_date', tl.start_date,
               'end_date', tl.end_date,
               'unit_label', tl.unit_label,
               'property_id', tl.property_id,
               'property_name', tl.property_name,
               -- Both fall straight out of the same two sums, because FIFO
               -- redistributes coverage between periods but never changes the
               -- totals: what is owed is dues minus payments, and a credit is
               -- the same subtraction the other way round. The screen shows
               -- these two numbers and nothing else, which is why the
               -- per-period walk it used to fetch was wasted work.
               'total_outstanding', greatest(
                 coalesce(d.total_due, 0) - coalesce(p.total_paid, 0), 0)::numeric(14, 2),
               'credit', greatest(
                 coalesce(p.total_paid, 0) - coalesce(d.total_due, 0), 0)::numeric(14, 2))
               order by tl.status, tl.start_date desc nulls last)
      from tenant_leases tl
      left join due_by_lease  d on d.lease_id = tl.id
      left join paid_by_lease p on p.lease_id = tl.id
    ), '[]'::jsonb)
  ) end
  from t;
$$;

comment on function public.get_tenant_page(uuid) is
  'A tenant, their visible leases and each lease total, in one call, plus hidden_lease_count so the screen can say "agreements you cannot see" rather than drawing an RLS-filtered zero as a fact.';


-- -----------------------------------------------------------------------------
-- 5b. get_tenant_statement() — the same signal, by string replacement.
--
-- The statement is DESIGNED to be partial: its own comment at
-- 20260803000800_one_statement.sql:61-62 says "a manager holding one of a
-- tenant's three units gets a statement for that one". That stays. The problem
-- is only the empty case — zero scoped agreements makes the screen print
-- "Nothing is outstanding / This tenant has paid everything raised against
-- them", which for a tenant leasing entirely elsewhere is the flattest false
-- statement in the app.
--
-- Patched rather than rewritten, using the pg_get_functiondef + replace pattern
-- the 20260808000400–000900 rounds established, because rewriting it from the
-- source file would REVERT it: the explicit-IST fix for `as_of` exists only in
-- the deployed catalog (20260808000500:515-531 mutates it in place), and
-- 20260803000800:120 still literally reads `current_date`. Copying that source
-- forward would put this function back on UTC and nothing would catch it.
--
-- Guarded by `raise exception` if the anchor is absent — a replace that matches
-- nothing is the failure mode this convention exists to stop.
-- -----------------------------------------------------------------------------
do $$
declare
  v_src  text;
  v_new  text;
  v_from text := '''oldest_unpaid_due_date'', (select min(oldest_unpaid) from lease_totals)';
  v_to   text := '''oldest_unpaid_due_date'', (select min(oldest_unpaid) from lease_totals),'
                 || E'\n    ''hidden_lease_count'', greatest('
                 || E'\n      coalesce((select tot.total_leases from public.tenant_lease_totals() tot'
                 || E'\n                where tot.tenant_id = p_tenant_id), 0)'
                 || E'\n      - (select count(*) from scoped_leases), 0)';
begin
  v_src := pg_get_functiondef('public.get_tenant_statement(uuid, date)'::regprocedure);

  if position(v_from in v_src) = 0 then
    raise exception
      'get_tenant_statement: expected anchor not found — refusing to patch a function whose shape has changed. Re-derive the replacement before re-running.';
  end if;

  v_new := replace(v_src, v_from, v_to);
  execute v_new;
end $$;


-- -----------------------------------------------------------------------------
-- 6. Restore the grants the DROP in step 4 took with it.
--
-- get_tenant_page() was replaced, not dropped, so it keeps its grants; only the
-- directory needs re-granting. Both are listed in the 20260802000200 allow-list,
-- and 02_rls_test.sql asserts `authenticated` holds exactly that set — the count
-- there moves by one for tenant_lease_totals().
-- -----------------------------------------------------------------------------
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
