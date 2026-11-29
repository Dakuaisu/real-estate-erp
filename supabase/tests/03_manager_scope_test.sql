-- =============================================================================
-- 03_manager_scope_test.sql
--
-- Two things, on their own fixtures so nothing here disturbs the counts asserted
-- in 02_rls_test.sql:
--
--   1. REGRESSION. Creating a lease used to fail for every role, owner_admin
--      included, with "new row violates row-level security policy". The cause
--      was not the INSERT policy but the SELECT policy that Postgres applies to
--      the new row when the statement carries a RETURNING clause — and PostgREST
--      adds one whenever the client asks for the inserted row, which the app's
--      .insert().select('id') does. leases_select called can_access_lease(id),
--      which looks the lease up in public.leases; a row written by the current
--      command is not visible to a STABLE function running on that command's
--      snapshot, so the lookup found nothing and the policy said no.
--
--      Every insert below therefore uses RETURNING deliberately. An assertion
--      that inserts without it would have passed against the broken policy and
--      proved nothing.
--
--   2. SCOPE. property_manager now has full control of the properties assigned
--      to them — units, tenants, leases and lease terms — and none at all
--      outside them.
--
-- Fixture: two properties. pm1 is assigned to the first only.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@example.test'),
  ('22222222-2222-2222-2222-222222222222', 'accounts@example.test'),
  ('33333333-3333-3333-3333-333333333333', 'pm1@example.test'),
  ('44444444-4444-4444-4444-444444444444', 'pm2@example.test');

insert into public.profiles (id, role, name, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin',      'Owner',       'owner@example.test'),
  ('22222222-2222-2222-2222-222222222222', 'accountant',       'Accountant',  'accounts@example.test'),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager One', 'pm1@example.test'),
  ('44444444-4444-4444-4444-444444444444', 'property_manager', 'Manager Two', 'pm2@example.test');

insert into public.properties (id, name, type) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Andheri Building', 'residential'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'BKC Tower',        'commercial');

insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'Flat 101'),
  ('bbbbbbbb-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000002', 'Office 5A');

insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-000000000001', 'Anil Sharma',    '+919812345001'),
  ('cccccccc-0000-0000-0000-000000000002', 'Bharat Traders', '+919812345002');

insert into public.property_assignments (user_id, property_id) values
  ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-000000000001'),
  ('44444444-4444-4444-4444-444444444444', 'aaaaaaaa-0000-0000-0000-000000000002');


\echo ''
\echo '=== the reported defect: insert ... returning ====================='
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare v_id uuid;
begin
  perform public._assert('owner_admin is recognised as owner_admin', public.is_owner_admin());

  -- The exact shape the app sends. This is the assertion that was failing.
  insert into public.leases (unit_id, tenant_id, due_day, deposit, escalation_terms)
  values ('bbbbbbbb-0000-0000-0000-000000000001',
          'cccccccc-0000-0000-0000-000000000001', 5, null, null)
  returning id into v_id;
  perform public._assert('owner_admin can create a lease and read it back', v_id is not null);

  -- The row must also be visible to an ordinary select afterwards.
  perform public._assert('the new lease is visible to its creator',
    exists (select 1 from public.leases where id = v_id));

  delete from public.leases where id = v_id;
end $$;


\echo ''
\echo '=== property_manager, inside their own property =================='
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_lease uuid; v_tenant uuid; v_unit uuid; v_n int;
begin
  -- A manager creating a tenant has to be able to read it straight back, even
  -- though no lease links that tenant to their property yet. That is what
  -- tenants.created_by is for.
  insert into public.tenants (name, phone)
  values ('New Arrival', '+919812345009')
  returning id into v_tenant;
  perform public._assert('pm1 can create a tenant and read it back', v_tenant is not null);

  perform public._assert('the tenant pm1 created is visible with no lease yet',
    exists (select 1 from public.tenants where id = v_tenant));

  perform public._assert('created_by was stamped from the session, not the client',
    (select created_by from public.tenants where id = v_tenant)
      = '33333333-3333-3333-3333-333333333333');

  insert into public.units (property_id, label)
  values ('aaaaaaaa-0000-0000-0000-000000000001', 'Flat 102')
  returning id into v_unit;
  perform public._assert('pm1 can add a unit to their own property', v_unit is not null);

  insert into public.leases (unit_id, tenant_id, due_day)
  values (v_unit, v_tenant, 7)
  returning id into v_lease;
  perform public._assert('pm1 can create a lease and read it back', v_lease is not null);

  -- ... and the whole chain they just built is visible to them.
  select count(*) into v_n from public.leases where id = v_lease;
  perform public._assert_num('pm1 sees the lease they created', v_n, 1);

  perform public._assert_rows('pm1 can correct the terms on it', $q$
    update public.leases set deposit = 43000
    where unit_id in (select id from public.units where label = 'Flat 102')
  $q$, 1);

  perform public._assert_rows('pm1 can rename a unit in their own property', $q$
    update public.units set label = 'Flat 102A'
    where label = 'Flat 102'
  $q$, 1);
end $$;


\echo ''
\echo '=== property_manager, outside their assignments =================='
do $$
begin
  perform public._assert_denied('pm1 cannot create a lease on another property''s unit', $q$
    insert into public.leases (unit_id, tenant_id, due_day)
    values ('bbbbbbbb-0000-0000-0000-000000000002',
            'cccccccc-0000-0000-0000-000000000002', 5)
    returning id
  $q$);

  perform public._assert_denied('pm1 cannot add a unit to another property', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000002', 'Sneaky Unit')
  $q$);

  perform public._assert_denied('pm1 cannot create a property', $q$
    insert into public.properties (name, type) values ('Mine Now', 'residential')
  $q$);

  -- created_by is the manager's own id, enforced by the policy rather than
  -- trusted from the request body.
  perform public._assert_denied('pm1 cannot create a tenant owned by someone else', $q$
    insert into public.tenants (name, phone, created_by)
    values ('Planted', '+919812345010', '44444444-4444-4444-4444-444444444444')
  $q$);

  -- Targeted at the lease pm1 actually created above. Aiming these at a lease
  -- they cannot see would prove nothing: RLS filters the row out, the statement
  -- matches nothing, and "no rows changed" would read as a denial.
  perform public._assert_denied('pm1 still cannot move a lease to another unit', $q$
    update public.leases set unit_id = 'bbbbbbbb-0000-0000-0000-000000000002'
    where unit_id in (select id from public.units where label = 'Flat 102A')
  $q$);

  perform public._assert_denied('pm1 still cannot swap the tenant on a lease', $q$
    update public.leases set tenant_id = 'cccccccc-0000-0000-0000-000000000002'
    where unit_id in (select id from public.units where label = 'Flat 102A')
  $q$);

  perform public._assert_no_rows('pm1 cannot delete a unit', $q$
    delete from public.units where label = 'Flat 102A'
  $q$);
end $$;


\echo ''
\echo '=== one manager sees another manager''s tenant, and nothing else =='
do $$ begin perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true); end $$;

do $$
declare v_n int;
begin
  -- Inverted by 20260810000100. The tenant row is portfolio-wide now, so that
  -- any manager can attach anyone to a unit of their own.
  select count(*) into v_n from public.tenants where name = 'New Arrival';
  perform public._assert_num('pm2 can see the tenant pm1 created', v_n, 1);

  -- The two controls. The change was to tenants_select alone; if it had leaked
  -- into the property graph, these move. They are the reason the block above is
  -- an inversion rather than a deletion.
  select count(*) into v_n from public.units where label = 'Flat 102A';
  perform public._assert_num('pm2 cannot see the unit pm1 created', v_n, 0);

  select count(*) into v_n from public.leases;
  perform public._assert_num('pm2 sees no leases on the other property', v_n, 0);
end $$;


\echo ''
\echo '=== the accountant is still read-only ============================'
do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;

do $$
declare v_n int;
begin
  select count(*) into v_n from public.properties;
  perform public._assert_num('accountant still reads the whole portfolio', v_n, 2);

  perform public._assert_denied('accountant cannot create a lease', $q$
    insert into public.leases (unit_id, tenant_id, due_day)
    values ('bbbbbbbb-0000-0000-0000-000000000001',
            'cccccccc-0000-0000-0000-000000000001', 5)
    returning id
  $q$);

  perform public._assert_denied('accountant cannot create a tenant', $q$
    insert into public.tenants (name, phone) values ('Nope', '+919812345011')
  $q$);

  perform public._assert_denied('accountant cannot create a unit', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000001', 'Nope')
  $q$);
end $$;

\echo ''
\echo '=== a tenant a manager can see, they can also work with =========='
-- The workflow the app offers is: add the tenant, upload their ID proof, then
-- create the lease. Before 20260803000500 the middle step failed — the manager
-- could see the tenant they had just created but could not add a document to it
-- until a lease existed, and the refusal arrived after the file had already gone
-- to Drive. Two separate assertions because they are two separate policies.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_t uuid; v_doc uuid; v_n int;
begin
  insert into public.tenants (name, phone) values ('Fresh Prospect', '+919812345021')
  returning id into v_t;
  perform public._assert('a manager can create a tenant', v_t is not null);

  select count(*) into v_n from public.tenants where id = v_t;
  perform public._assert_num('and see it before any lease exists', v_n, 1);

  insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
  values ('tenant', v_t, 'drive-fresh-1', 'aadhaar.pdf',
          '33333333-3333-3333-3333-333333333333')
  returning id into v_doc;
  perform public._assert('and add their ID proof before any lease exists', v_doc is not null);

  select count(*) into v_n from public.documents where id = v_doc;
  perform public._assert_num('and read it back', v_n, 1);
end $$;


\echo ''
\echo '=== a prospective tenant is offered to the manager placing them ==='
-- An unleased tenant entered by the office used to be invisible to every
-- manager, so the manager creating the lease could not pick them and would enter
-- the same person again. They are visible now; a tenant leasing somebody else's
-- building still is not.
reset role;
insert into public.tenants (id, name, phone, created_by) values
  ('cccccccc-0000-0000-0000-0000000000e1', 'Office Prospect', '+919812345022',
   '11111111-1111-1111-1111-111111111111');

-- Bharat Traders has no lease in this fixture, so "unleased" would legitimately
-- make them visible to everyone. Give them one on pm2's building, so the privacy
-- assertion below is about the rule rather than about the fixture.
insert into public.leases (unit_id, tenant_id, due_day)
values ('bbbbbbbb-0000-0000-0000-000000000002',
        'cccccccc-0000-0000-0000-000000000002', 5);

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_n int; v_lease uuid;
begin
  select count(*) into v_n from public.tenants
   where id = 'cccccccc-0000-0000-0000-0000000000e1';
  perform public._assert_num('pm1 can see a tenant nobody has leased', v_n, 1);

  -- Leased, and to a building pm1 does not manage. Visible since
  -- 20260810000100: the boundary between two managers is now drawn around the
  -- agreement and the documents, not around the person. The two assertions
  -- underneath are where that boundary actually is.
  select count(*) into v_n from public.tenants
   where id = 'cccccccc-0000-0000-0000-000000000002';
  perform public._assert_num('and another manager''s leased tenant too', v_n, 1);

  select count(*) into v_n from public.leases
   where tenant_id = 'cccccccc-0000-0000-0000-000000000002';
  perform public._assert_num('but not that tenant''s agreement', v_n, 0);

  perform public._assert_no_rows('nor the right to edit them', $q$
    update public.tenants set phone = '+919990006666'
     where id = 'cccccccc-0000-0000-0000-000000000002' returning id$q$);


  -- And the point of seeing them: pm1 can put them in one of their own units.
  insert into public.units (id, property_id, label)
  values ('bbbbbbbb-0000-0000-0000-0000000000e1',
          'aaaaaaaa-0000-0000-0000-000000000001', 'Flat 199');
  insert into public.leases (unit_id, tenant_id, due_day)
  values ('bbbbbbbb-0000-0000-0000-0000000000e1',
          'cccccccc-0000-0000-0000-0000000000e1', 5)
  returning id into v_lease;
  perform public._assert('and create their lease', v_lease is not null);

  -- Now that they are leased to pm1's property, they are still visible — by the
  -- lease branch rather than the unleased one.
  select count(*) into v_n from public.tenants
   where id = 'cccccccc-0000-0000-0000-0000000000e1';
  perform public._assert_num('and they stay visible once placed', v_n, 1);
end $$;
reset role;

-- pm2 manages the other building. Before 20260810000100 the prospect vanished
-- from their view the moment pm1 placed them — the unleased branch had been the
-- only thing making them visible. They now stay visible, which is the point: pm2
-- must be able to give the same person a unit in their own building. What pm2
-- must NOT gain is anything hanging off the agreement pm1 just created.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true); end $$;
do $$
declare v_n int;
begin
  select count(*) into v_n from public.tenants
   where id = 'cccccccc-0000-0000-0000-0000000000e1';
  perform public._assert_num('a placed tenant stays visible to the other manager', v_n, 1);

  -- The control. This is the multi-manager tenant the owner asked for, and the
  -- line between "can place them" and "can read their affairs" is exactly here.
  select count(*) into v_n from public.leases
   where tenant_id = 'cccccccc-0000-0000-0000-0000000000e1';
  perform public._assert_num('but not the agreement the other manager wrote', v_n, 0);

  perform public._assert_no_rows('and cannot edit their record', $q$
    update public.tenants set phone = '+919990008888'
     where id = 'cccccccc-0000-0000-0000-0000000000e1' returning id$q$);
end $$;
reset role;


\echo ''
\echo '=== manager scope suite passed ==================================='

\echo ''
\echo '=== a manager cannot rewrite renewal history (BUG-002) ==========='
do $$
declare
  v_a uuid; v_b uuid; v_msg text; v_rows int;
begin
  /*
   * renewed_from_lease_id is structural history only renew_lease() should write,
   * and it was the one column of that kind the manager column-scope trigger did
   * not cover. Since 20260804000200 made get_lease_deposit walk the renewal
   * chain, setting it by hand makes a lease with an empty deposit ledger report
   * another lease's deposit as held — reproduced at 80,000 on a lease that had
   * received nothing.
   */
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);

  -- Both on the property this manager IS assigned to. That matters: an UPDATE
  -- filtered out by RLS affects zero rows and raises nothing, so testing this
  -- against a lease the manager cannot see would pass for the wrong reason and
  -- prove nothing about the trigger.
  v_a := public._mk_lease('LIN1', 10000, 5, 'aaaaaaaa-0000-0000-0000-000000000001');
  v_b := public._mk_lease('LIN2', 10000, 5, 'aaaaaaaa-0000-0000-0000-000000000001');
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
  values (v_a, 'received', 80000, current_date - 30, 'UPI');

  perform public._assert_num('lease B holds no deposit to begin with',
    (public.get_lease_deposit(v_b) ->> 'held')::numeric, 0);

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);

  -- First prove the manager can edit this lease at all, so that the refusal
  -- below is the trigger refusing and not RLS filtering the row away.
  -- due_day, not deposit: this block asserts on lease B's deposit ledger either
  -- side of here, and writing the column get_lease_deposit reads would make the
  -- proof-of-write muddy the thing being proved.
  update public.leases set due_day = 11 where id = v_b;
  get diagnostics v_rows = row_count;
  perform public._assert_num('the manager really can edit this lease', v_rows, 1);

  begin
    update public.leases set renewed_from_lease_id = v_a where id = v_b;
    perform public._assert('a manager cannot re-point renewal history', false, 'the update was accepted');
  exception when others then
    v_msg := sqlerrm;
    perform public._assert('a manager cannot re-point renewal history',
      v_msg like '%Renewal history cannot be edited%', v_msg);
  end;
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);

  perform public._assert_num('so no deposit is inherited from an unrelated lease',
    (public.get_lease_deposit(v_b) ->> 'held')::numeric, 0);
end $$;

rollback;
