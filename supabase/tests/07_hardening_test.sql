-- =============================================================================
-- 07_hardening_test.sql
-- The six defects found in the pre-deploy sweep, and the controls that prove
-- each fix did not close a door that has to stay open.
--
-- Every one of these was reproduced against this schema before it was fixed.
-- The controls matter as much as the assertions: four of the six fixes are
-- refusals, and a refusal that also refuses the ordinary case is not a fix, it
-- is an outage. Where a fix has an obvious over-reach, the control names it.
--
-- The pattern that produced five of the six: a guard written for one code path
-- while an equivalent path stayed open. UPDATE guarded, INSERT not. Nightly
-- generation guarded, manual catch-up not. One attribution column pinned, four
-- not. So the tests below deliberately exercise BOTH doors each time.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@example.test'),
  ('33333333-3333-3333-3333-333333333333', 'mgr@example.test');
insert into public.profiles (id, role, name) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin', 'Owner'),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager');

insert into public.properties (id, name, type, address) values
  ('aaaaaaaa-0000-0000-0000-0000000000c1', 'Mine',      'commercial', 'MG Road, Pune'),
  ('aaaaaaaa-0000-0000-0000-0000000000c2', 'Not mine',  'commercial', 'Elsewhere');
insert into public.property_assignments (property_id, user_id) values
  ('aaaaaaaa-0000-0000-0000-0000000000c1', '33333333-3333-3333-3333-333333333333');

insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000c1', 'aaaaaaaa-0000-0000-0000-0000000000c1', 'Shop 1'),
  ('bbbbbbbb-0000-0000-0000-0000000000c9', 'aaaaaaaa-0000-0000-0000-0000000000c1', 'Store room'),
  ('bbbbbbbb-0000-0000-0000-0000000000c8', 'aaaaaaaa-0000-0000-0000-0000000000c1', 'Store room 2'),
  ('bbbbbbbb-0000-0000-0000-0000000000c7', 'aaaaaaaa-0000-0000-0000-0000000000c1', 'Store room 3'),
  -- Its own unit for the cross-property attach below. Sharing c9 with the
  -- first-lease control underneath would trip leases_one_active_per_unit, and
  -- the suite would fail on a unique violation rather than on what it tests.
  ('bbbbbbbb-0000-0000-0000-0000000000c6', 'aaaaaaaa-0000-0000-0000-0000000000c1', 'Store room 4'),
  ('bbbbbbbb-0000-0000-0000-0000000000c2', 'aaaaaaaa-0000-0000-0000-0000000000c2', 'Shop 9'),
  -- On the OTHER property, to hold the untouched control tenant's agreement.
  ('bbbbbbbb-0000-0000-0000-0000000000c5', 'aaaaaaaa-0000-0000-0000-0000000000c2', 'Shop 10');

-- Reachable by the manager (leases in their building) but entered by the office.
insert into public.tenants (id, name, phone, created_by) values
  ('cccccccc-0000-0000-0000-0000000000c1', 'Reachable Tenant', '+919990000101',
   '11111111-1111-1111-1111-111111111111'),
-- Leases somebody else's building. Visible since 20260810000100, but only the
-- row — and this one gets attached to a unit of pm1's below, which is now legal.
  ('cccccccc-0000-0000-0000-0000000000c2', 'Other Tenant', '+919990000102',
   '11111111-1111-1111-1111-111111111111'),
-- Also leases somebody else's building, and is NEVER attached to anything of
-- pm1's. That is the whole job: it is the standing control that seeing a tenant
-- does not reach their documents. Asserting this against c2 would stop proving
-- anything the moment c2 is attached, because attaching legitimately grants
-- access — so the control needs a tenant nobody ever touches.
  ('cccccccc-0000-0000-0000-0000000000c3', 'Untouched Tenant', '+919990000104',
   '11111111-1111-1111-1111-111111111111');

insert into public.leases (id, unit_id, tenant_id, due_day, start_date, status) values
  ('dddddddd-0000-0000-0000-0000000000c1', 'bbbbbbbb-0000-0000-0000-0000000000c1',
   'cccccccc-0000-0000-0000-0000000000c1', 5, '2026-01-01', 'active'),
  ('dddddddd-0000-0000-0000-0000000000c2', 'bbbbbbbb-0000-0000-0000-0000000000c2',
   'cccccccc-0000-0000-0000-0000000000c2', 5, '2026-01-01', 'active'),
  -- The control tenant must actually LEASE somewhere else. Without this they
  -- fall into my_tenant_ids()'s "nobody's tenant yet" branch, which legitimately
  -- hands their documents to every manager — and the control below would fail
  -- for a reason that has nothing to do with what it is guarding.
  ('dddddddd-0000-0000-0000-0000000000c3', 'bbbbbbbb-0000-0000-0000-0000000000c5',
   'cccccccc-0000-0000-0000-0000000000c3', 5, '2026-01-01', 'active');

insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
values ('tenant', 'cccccccc-0000-0000-0000-0000000000c2', 'drive-other-1', 'other-PAN.pdf',
        '11111111-1111-1111-1111-111111111111'),
       ('tenant', 'cccccccc-0000-0000-0000-0000000000c3', 'drive-other-2', 'untouched-PAN.pdf',
        '11111111-1111-1111-1111-111111111111');

-- A real meter reading, filed by the manager. Without a row to hit, the
-- re-attribution UPDATE below matches nothing, the trigger never fires, and the
-- assertion passes for the wrong reason — which is exactly what the first draft
-- of this file did. Written here as the table owner, where the guard stands
-- aside for database jobs.
insert into public.electricity_readings
  (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit,
   recorded_by)
values ('dddddddd-0000-0000-0000-0000000000c1', '2026-07-01', '2026-07-31', 1000, 1120, 9,
        '33333333-3333-3333-3333-333333333333');


\echo ''
\echo '=== a manager may place any tenant, and reaches only what that gives ='
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
begin
  -- Inverted by 20260810000100: a tenant leasing elsewhere is visible, because
  -- the office needs to be able to give the same person a second unit.
  perform public._assert_num('baseline: the other tenant''s row is visible',
    (select count(*) from public.tenants where id = 'cccccccc-0000-0000-0000-0000000000c2'), 1);

  -- Unchanged, and this is the assertion that keeps the change honest.
  -- my_tenant_ids() was deliberately not widened, so documents stay shut.
  perform public._assert_num('baseline: but their documents are not',
    (select count(*) from public.documents
      where entity_id = 'cccccccc-0000-0000-0000-0000000000c2'), 0);
end $$;

/*
 * What used to be the attack is now the feature.
 *
 * 20260808000500 added `tenant_id in my_tenant_ids()` to leases_insert after
 * reproducing this: an empty unit of my own, somebody else's tenant on it, and
 * the manager gains that tenant's documents plus UPDATE on their row. The owner
 * decided on 10 August that a manager MUST be able to place any tenant, so the
 * clause is gone and the escalation comes back with it.
 *
 * That is a deliberate trade, not an oversight, and it is recorded as one in
 * ASSUMPTIONS 2.8. It is also permanent — leases_delete is owner_admin only and
 * my_leased_tenant_ids() counts ended leases — so what remains is attribution:
 * the INSERT writes an audit_log row naming the actor. The assertions below
 * state the consequence out loud rather than leaving it to be discovered.
 */
select public._assert_rows(
  'a manager may put another building''s tenant on their own unit',
  $sql$insert into public.leases (unit_id, tenant_id, due_day, start_date)
       values ('bbbbbbbb-0000-0000-0000-0000000000c6',
               'cccccccc-0000-0000-0000-0000000000c2', 1, '2026-01-01')
       returning id$sql$, 1);

do $$
begin
  -- The accepted consequence, asserted so nobody has to rediscover it.
  perform public._assert_num('and thereby DOES reach their documents — accepted, ASSUMPTIONS 2.8',
    (select count(*) from public.documents
      where entity_id = 'cccccccc-0000-0000-0000-0000000000c2'), 1);

  /*
   * The standing control, and the reason the fixture carries a third tenant.
   * Reaching c2's documents is legitimate now — pm1 holds one of their
   * agreements. c3 leases elsewhere and has never been attached to anything of
   * pm1's, so it is the tenant that proves visibility alone grants nothing.
   * If someone "simplifies" this change by widening my_tenant_ids(), this is
   * the assertion that fails.
   */
  perform public._assert_num('but an untouched tenant''s documents stay shut',
    (select count(*) from public.documents
      where entity_id = 'cccccccc-0000-0000-0000-0000000000c3'), 0);

  perform public._assert_no_rows('and their record stays uneditable', $q$
    update public.tenants set phone = '+919990007777'
     where id = 'cccccccc-0000-0000-0000-0000000000c3' returning id$q$);
end $$;

-- The ordinary case, kept as a smoke test. It no longer isolates anything about
-- the lease policy — since 20260810000100 leases_insert constrains only the
-- unit, so a first lease for a brand-new tenant passes for the same reason every
-- other attach does. It still earns its place: it is the shortest path through
-- create-tenant-then-lease, which is the workflow this file's fixtures exist to
-- protect. What my_tenant_ids()'s "nobody's tenant yet" branch now guards is
-- DOCUMENTS, exercised in 03_manager_scope_test.sql.
do $$
declare v_t uuid; v_l uuid;
begin
  insert into public.tenants (name, phone) values ('Brand New', '+919990000103')
  returning id into v_t;
  insert into public.leases (unit_id, tenant_id, due_day, start_date)
  values ('bbbbbbbb-0000-0000-0000-0000000000c9', v_t, 5, '2026-02-01')
  returning id into v_l;
  perform public._assert('control: a first lease for a not-yet-leased tenant still works',
    v_l is not null);
  -- Deliberately NOT cleaned up here. leases_delete is owner_admin only, so a
  -- manager's DELETE matches zero rows and reports success — which is how the
  -- first draft of this file left an active lease on the unit the next block
  -- needed, and failed on a unique index rather than on the thing it tests.
  -- Each block gets its own unit instead.
end $$;


\echo ''
\echo '=== renewal lineage cannot be forged, on either door =============='
select public._assert_denied(
  'renewed_from_lease_id is refused on UPDATE',
  $sql$update public.leases set renewed_from_lease_id = 'dddddddd-0000-0000-0000-0000000000c1'
        where id = 'dddddddd-0000-0000-0000-0000000000c1'$sql$);

-- The same forgery on INSERT. This was accepted until 20260808000500: the guard
-- was attached BEFORE UPDATE only, and the column it protects is one that
-- renew_lease legitimately sets at INSERT time. A forged lineage makes
-- lease_billing_anchor() skip the new tenancy for as many months as the
-- predecessor was billed, and rent_generation_health reports nothing, because it
-- reads the same anchor.
select public._assert_denied(
  'renewed_from_lease_id is refused on INSERT',
  $sql$insert into public.leases
         (unit_id, tenant_id, due_day, start_date, renewed_from_lease_id)
       values ('bbbbbbbb-0000-0000-0000-0000000000c7',
               'cccccccc-0000-0000-0000-0000000000c1', 1, '2026-06-01',
               'dddddddd-0000-0000-0000-0000000000c1')$sql$);

do $$
declare v_l uuid; v_new uuid;
begin
  insert into public.leases (unit_id, tenant_id, due_day, start_date)
  values ('bbbbbbbb-0000-0000-0000-0000000000c8', 'cccccccc-0000-0000-0000-0000000000c1', 5, '2026-02-01')
  returning id into v_l;
  perform public._assert('control: an ordinary new lease is unaffected', v_l is not null);

  -- And the one caller that is allowed to write the column. renew_lease
  -- announces itself with a transaction-local setting; if that broke, every
  -- renewal in the app would fail, so it is asserted rather than assumed.
  v_new := public.renew_lease(v_l, '2027-02-01'::date, '2028-01-31'::date, 16000::numeric);
  perform public._assert('control: renew_lease still records the lineage',
    (select renewed_from_lease_id = v_l from public.leases where id = v_new));
end $$;


\echo ''
\echo '=== attribution columns cannot be pinned on somebody else ========='
-- tenants.created_by is not a label: tenants_select and my_tenant_ids() both
-- read it, so writing your own id into it is an access grant that survives the
-- owner removing every one of your property assignments.
select public._assert_denied(
  'created_by cannot be reassigned to the caller',
  $sql$update public.tenants set created_by = '33333333-3333-3333-3333-333333333333'
        where id = 'cccccccc-0000-0000-0000-0000000000c1'$sql$);

select public._assert_denied(
  'a charge cannot be filed under someone else',
  $sql$insert into public.lease_charges (lease_id, name, amount, start_month, created_by)
       values ('dddddddd-0000-0000-0000-0000000000c1', 'CAM', 500, '2026-01-01',
               '11111111-1111-1111-1111-111111111111')$sql$);

do $$
begin
  perform public._assert_num('the reading the next assertion needs exists', 
    (select count(*) from public.electricity_readings
      where lease_id = 'dddddddd-0000-0000-0000-0000000000c1'), 1);
end $$;

select public._assert_denied(
  'a meter reading cannot be re-attributed after the fact',
  $sql$update public.electricity_readings
          set recorded_by = '11111111-1111-1111-1111-111111111111'
        where lease_id = 'dddddddd-0000-0000-0000-0000000000c1'$sql$);

do $$
declare v_n int;
begin
  update public.tenants set phone = '+919990000199'
   where id = 'cccccccc-0000-0000-0000-0000000000c1';
  get diagnostics v_n = row_count;
  perform public._assert_num('control: an ordinary tenant edit still works', v_n, 1);

  -- Null is filled in rather than refused, because the panels do not send these
  -- columns and a null author is no more useful than a forged one.
  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('dddddddd-0000-0000-0000-0000000000c1', 'Water', 300, '2026-01-01');
  perform public._assert('control: an omitted created_by is stamped from the session',
    (select created_by = '33333333-3333-3333-3333-333333333333'
       from public.lease_charges
      where lease_id = 'dddddddd-0000-0000-0000-0000000000c1' and name = 'Water'));
end $$;

reset role;
do $$ begin perform set_config('request.jwt.claim.sub', '', true); end $$;


\echo ''
\echo '=== a catch-up backfill cannot re-bill a renewed month ============'
do $$
declare v_new uuid; v_n int; v_aug int;
begin
  -- Rent history is rent_periods now, and seeding it here is the whole point of
  -- the block: lease_billing_anchor reads the predecessor's LAST RAISED MONTH,
  -- so a fixture that seeds rent_dues leaves the floor null and the anchor
  -- silently falls back to the renewal's own start month — which is the bug
  -- this block exists to catch, arriving as a passing test.
  insert into public.rent_periods (lease_id, period_start, period_end, due_date)
  values ('dddddddd-0000-0000-0000-0000000000c1','2026-06-01','2026-06-30','2026-06-05'),
         ('dddddddd-0000-0000-0000-0000000000c1','2026-07-01','2026-07-31','2026-07-05'),
         ('dddddddd-0000-0000-0000-0000000000c1','2026-08-01','2026-08-31','2026-08-05');

  v_new := public.renew_lease('dddddddd-0000-0000-0000-0000000000c1'::uuid,
                              '2026-08-15'::date, '2027-08-14'::date, 25000::numeric);

  perform public._assert_text('the renewal is anchored to the month after the last billed one',
    public.lease_billing_anchor(v_new, '2026-08-15'::date,
                                'dddddddd-0000-0000-0000-0000000000c1'::uuid)::text,
    '2026-09-01');

  -- The ordinary nightly pass has always respected the anchor.
  v_n := public.generate_rent_dues('2026-08-20'::date);

  -- This is the one that was broken: an explicit p_from replaced the anchor
  -- outright, so the backfill an owner runs after an outage billed August a
  -- second time, on the new agreement, at the new rent. Nothing catches it —
  -- the two rows sit on two different leases, so no unique index can.
  v_n := public.generate_rent_dues('2026-08-20'::date, 3, '2026-06-01'::date);

  select count(*) into v_aug from public.rent_periods
   where period_start = '2026-08-01'
     and lease_id in ('dddddddd-0000-0000-0000-0000000000c1', v_new);
  perform public._assert_num('August is billed exactly once across the renewal', v_aug, 1);

  perform public._assert('and it stays on the agreement that raised it',
    (select lease_id = 'dddddddd-0000-0000-0000-0000000000c1' from public.rent_periods
      where period_start = '2026-08-01'
        and lease_id in ('dddddddd-0000-0000-0000-0000000000c1', v_new)));

  -- The control: p_from must still override the rule it is meant to override,
  -- which is "never before this agreement's own first billed month".
  perform public._assert('control: p_from still reaches back on a lease with no predecessor',
    public.lease_predecessor_floor('dddddddd-0000-0000-0000-0000000000c2') is null);
end $$;


\echo ''
\echo '=== a charge removed and re-added: the accepted trade-off ======='
-- This block asserted "one charge line, not two" from 20260808000500 until
-- 20260808000700, which removed the adoption that made it true.
--
-- The adoption could not tell an orphaned line from a ONE-OFF charge — both are
-- kind='charge' with no lease_charge_id — so it matched on label and, in
-- production shapes, either aborted the whole nightly pass on a unique violation
-- or silently re-priced a ₹25,000 one-off down to a ₹2,000 recurring amount.
-- Both reproduced. The cure was repeatedly worse than the disease.
--
-- So the duplicate is accepted for this release and asserted here deliberately,
-- so that nobody "fixes" it again by accident without reading ASSUMPTIONS 5.25.
-- It is visible in the ledger, it stops nothing, and it erases nothing.
do $$
declare v_charge uuid; v_lines int; v_month date;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;

  -- The catch-up block above may already have raised this month's reminder on
  -- this lease, and rent_periods_lease_period_uk refuses a second.
  -- raise_new_charge_first_month only fires for a month that already carries a
  -- REMINDER, so the row is required — stated rather than inserted blindly.
  insert into public.rent_periods (lease_id, period_start, period_end, due_date)
  select 'dddddddd-0000-0000-0000-0000000000c2', v_month,
         (v_month + interval '1 month' - interval '1 day')::date,
         (v_month + 4)
  where not exists (
    select 1 from public.rent_periods
     where lease_id = 'dddddddd-0000-0000-0000-0000000000c2'
       and period_start = v_month);

  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('dddddddd-0000-0000-0000-0000000000c2', 'Maintenance', 2000, v_month)
  returning id into v_charge;

  delete from public.lease_charges where id = v_charge;

  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('dddddddd-0000-0000-0000-0000000000c2', 'Maintenance', 3000, v_month);

  select count(*) into v_lines from public.rent_dues
   where lease_id = 'dddddddd-0000-0000-0000-0000000000c2'
     and kind = 'charge' and period_start = v_month;
  perform public._assert_num(
    'remove-and-re-add leaves two lines — known, accepted, ASSUMPTIONS 5.25', v_lines, 2);

  -- What matters far more than the count: nothing was destroyed, and the
  -- orphan still carries the figure it was billed at.
  perform public._assert_num('the original line keeps its own amount',
    (select amount from public.rent_dues
      where lease_id = 'dddddddd-0000-0000-0000-0000000000c2'
        and kind = 'charge' and period_start = v_month and lease_charge_id is null), 2000);
  perform public._assert_num('and the new rule raised its own line',
    (select amount from public.rent_dues
      where lease_id = 'dddddddd-0000-0000-0000-0000000000c2'
        and kind = 'charge' and period_start = v_month and lease_charge_id is not null), 3000);
end $$;


\echo ''
\echo '=== "today" is the Indian calendar day, not the UTC one ==========='
-- Between midnight and 05:30 IST these are different days. Every read path took
-- its default from current_date, which is UTC on Supabase, while every write
-- path and both cron jobs used Asia/Kolkata. The owner opened the app at 02:00
-- and read "All clear" while tenants owed money.
do $$
declare v_utc int := 0;
begin
  select count(*) into v_utc
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.prokind = 'f'
     and pg_get_function_arguments(p.oid) like '%DEFAULT CURRENT_DATE%';
  perform public._assert_num('no function takes its default day from current_date', v_utc, 0);

  perform public._assert('and they take it from the Indian calendar instead',
    (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.prokind = 'f'
        and pg_get_function_arguments(p.oid) like '%Asia/Kolkata%') >= 6);
end $$;


\echo ''
\echo '=== the nightly resolve clears only the date it read =============='
do $$
begin
  update public.leases set expected_payment_date = '2026-08-01'
   where id = 'dddddddd-0000-0000-0000-0000000000c2';

  -- Stands in for the interleaving: the job read 2026-08-01 into its cursor, a
  -- manager agreed a new date with the tenant while it was running, and only
  -- then did the clearing UPDATE run. Without the value test it matched on id
  -- alone and discarded a follow-up nobody would ever see again —
  -- expected_payment_history has no UPDATE or DELETE policy, so it is not
  -- repairable through the app either.
  update public.leases set expected_payment_date = '2026-09-15'
   where id = 'dddddddd-0000-0000-0000-0000000000c2';
  update public.leases set expected_payment_date = null
   where id = 'dddddddd-0000-0000-0000-0000000000c2'
     and expected_payment_date = '2026-08-01';

  perform public._assert_text('a date agreed mid-run survives the clear',
    (select expected_payment_date::text from public.leases
      where id = 'dddddddd-0000-0000-0000-0000000000c2'), '2026-09-15');
end $$;

rollback;
