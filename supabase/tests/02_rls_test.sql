-- =============================================================================
-- 02_rls_test.sql
-- Access-control tests, run role by role directly against the database rather
-- than through the UI — Build Spec Section 10 ("test each role directly against
-- the Supabase API ... before considering access control done") and Section 4.
--
-- Each section switches to the `authenticated` database role and sets the JWT
-- `sub` claim exactly the way PostgREST does, so these assertions exercise the
-- real policies. Running as postgres would bypass RLS entirely and prove
-- nothing.
--
-- Fixture: two properties, one lease each, both overdue by 50,000.
--   pm1 is assigned to property 1 only
--   pm2 is assigned to property 2 only
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

-- -----------------------------------------------------------------------------
-- Fixtures (as the table owner, so RLS does not interfere with setup)
-- -----------------------------------------------------------------------------
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@example.test'),
  ('22222222-2222-2222-2222-222222222222', 'accounts@example.test');
insert into auth.users (id, phone) values
  ('33333333-3333-3333-3333-333333333333', '+919000000001'),
  ('44444444-4444-4444-4444-444444444444', '+919000000002');

insert into public.profiles (id, role, name, email, phone) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin',      'Owner',       'owner@example.test',    null),
  ('22222222-2222-2222-2222-222222222222', 'accountant',       'Accountant',  'accounts@example.test', null),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager One', null, '+919000000001'),
  ('44444444-4444-4444-4444-444444444444', 'property_manager', 'Manager Two', null, '+919000000002');

insert into public.properties (id, name, type, address) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Andheri Building', 'residential', 'Andheri West, Mumbai'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'BKC Tower',        'commercial',  'BKC, Mumbai');

insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'Flat 101'),
  ('bbbbbbbb-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000002', 'Office 5A');

insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-000000000001', 'Anil Sharma',  '+919812345001'),
  ('cccccccc-0000-0000-0000-000000000002', 'Bharat Traders', '+919812345002');

insert into public.leases (id, unit_id, tenant_id, due_day) values
  ('dddddddd-0000-0000-0000-000000000001', 'bbbbbbbb-0000-0000-0000-000000000001',
   'cccccccc-0000-0000-0000-000000000001', 5),
  ('dddddddd-0000-0000-0000-000000000002', 'bbbbbbbb-0000-0000-0000-000000000002',
   'cccccccc-0000-0000-0000-000000000002', 5);

do $$
begin
  perform public._mk_due('dddddddd-0000-0000-0000-000000000001', '2026-06-01', 50000);
  perform public._mk_due('dddddddd-0000-0000-0000-000000000002', '2026-06-01', 90000);
end $$;

insert into public.property_assignments (user_id, property_id) values
  ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-000000000001'),
  ('44444444-4444-4444-4444-444444444444', 'aaaaaaaa-0000-0000-0000-000000000002');


\echo ''
\echo '=== property_manager 1 (assigned to Andheri Building only) ========'
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_n int; v_bal jsonb;
begin
  perform public._assert_text('pm1 my_role()', public.my_role()::text, 'property_manager');

  select count(*) into v_n from public.properties;
  perform public._assert_num('pm1 sees exactly 1 property', v_n, 1);
  select count(*) into v_n from public.properties p
    where p.id = 'aaaaaaaa-0000-0000-0000-000000000002';
  perform public._assert_num('pm1 cannot see the other property', v_n, 0);

  select count(*) into v_n from public.units;
  perform public._assert_num('pm1 sees only their unit', v_n, 1);

  -- Every tenant, since 20260810000100 — a manager must be able to find anyone
  -- in order to attach them to a unit. Phrased against the two fixture ids
  -- rather than a bare count(*), which would drift silently the next time this
  -- file gains a tenant.
  select count(*) into v_n from public.tenants t
    where t.id in ('cccccccc-0000-0000-0000-000000000001',
                   'cccccccc-0000-0000-0000-000000000002');
  perform public._assert_num('pm1 sees every tenant in the portfolio', v_n, 2);

  -- The control: the widening was tenants-table-only. If it had reached leases
  -- or units, these two would move with it.
  select count(*) into v_n from public.leases;
  perform public._assert_num('pm1 sees only their lease', v_n, 1);

  select count(*) into v_n from public.rent_dues;
  perform public._assert_num('pm1 sees only their rent dues', v_n, 1);

  -- Section 4: must not be able to read the assignment mapping itself.
  select count(*) into v_n from public.property_assignments;
  perform public._assert_num('pm1 cannot read the assignment mapping', v_n, 0);

  select count(*) into v_n from public.audit_log;
  perform public._assert_num('pm1 cannot read the audit log', v_n, 0);

  select count(*) into v_n from public.profiles;
  perform public._assert_num('pm1 sees only their own profile', v_n, 1);

  -- get_lease_balance over RPC must not leak another property's figures.
  perform public._assert('pm1 balance for another property is null',
    public.get_lease_balance('dddddddd-0000-0000-0000-000000000002', '2026-07-30') is null);

  v_bal := public.get_lease_balance('dddddddd-0000-0000-0000-000000000001', '2026-07-30');
  perform public._assert_num('pm1 balance for their own lease', (v_bal->>'total_outstanding')::numeric, 50000);

  -- Follow-up list is scoped by the same policies, with no role logic in it.
  select count(*) into v_n from public.get_follow_up_today('2026-07-30');
  perform public._assert_num('pm1 follow-up list has 1 row', v_n, 1);
  select count(*) into v_n from public.get_follow_up_today('2026-07-30') f
    where f.lease_id = 'dddddddd-0000-0000-0000-000000000001';
  perform public._assert_num('pm1 follow-up row is their own lease', v_n, 1);
end $$;

-- Writes: allowed
do $$
begin
  perform public._assert_rows('pm1 can log a payment on their lease', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 20000, '2026-07-30', 'UPI',
            '33333333-3333-3333-3333-333333333333')
  $q$, 1);

  perform public._assert_rows('pm1 can set the expected payment date', $q$
    update public.leases set expected_payment_date = '2026-08-05'
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$, 1);
end $$;

-- Writes: denied
do $$
begin
  perform public._assert_denied('pm1 cannot log a payment on another property''s lease', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000002', 1000, '2026-07-30', 'Cash',
            '33333333-3333-3333-3333-333333333333')
  $q$);

  perform public._assert_denied('pm1 cannot log a payment as another user', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 1000, '2026-07-30', 'Cash',
            '44444444-4444-4444-4444-444444444444')
  $q$);

  -- A manager owns the commercial terms of leases on their own properties.
  -- Restored immediately so the assertions further down still see the fixture
  -- they were written against.
  perform public._assert_rows('pm1 can change the commercial terms on their own lease', $q$
    update public.leases set deposit = 55000
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$, 1);
  update public.leases set deposit = null
    where id = 'dddddddd-0000-0000-0000-000000000001';

  perform public._assert_rows('pm1 can end their own lease', $q$
    update public.leases set status = 'ended'
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$, 1);
  update public.leases set status = 'active'
    where id = 'dddddddd-0000-0000-0000-000000000001';

  perform public._assert_denied('pm1 cannot move their own lease to another unit', $q$
    update public.leases set unit_id = 'bbbbbbbb-0000-0000-0000-000000000002'
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$);

  perform public._assert_denied('pm1 cannot create a property', $q$
    insert into public.properties (name, type) values ('Sneaky', 'residential')
  $q$);

  -- pm1 CAN now create tenants, units and leases on their own properties; that
  -- whole scope lives in 03_manager_scope_test.sql, on its own fixtures, so the
  -- rows it creates cannot skew the counts asserted later in this file.

  perform public._assert_denied('pm1 cannot create a rent due', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount)
    values ('dddddddd-0000-0000-0000-000000000001', '2026-08-01', '2026-08-31', '2026-08-05', 1)
  $q$);

  perform public._assert_denied('pm1 cannot grant themselves a property', $q$
    insert into public.property_assignments (user_id, property_id)
    values ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-000000000002')
  $q$);

  -- profiles_update has no policy that admits a property_manager, so the row is
  -- simply not visible for update: zero rows, no error.
  perform public._assert_no_rows('pm1 cannot promote themselves', $q$
    update public.profiles set role = 'owner_admin'
    where id = '33333333-3333-3333-3333-333333333333'
  $q$);
  perform public._assert_text('pm1 role is unchanged after the attempt',
    public.my_role()::text, 'property_manager');

  perform public._assert_denied('pm1 cannot write expected payment history', $q$
    insert into public.expected_payment_history
      (lease_id, tenant_id, expected_date, balance_at_time, outcome)
    values ('dddddddd-0000-0000-0000-000000000001',
            'cccccccc-0000-0000-0000-000000000001', '2026-07-01', 0, 'kept')
  $q$);

  perform public._assert_denied('pm1 cannot run the rent-due generation job', $q$
    select public.generate_rent_dues('2026-08-05')
  $q$);

  perform public._assert_denied('pm1 cannot run the expected-date resolution job', $q$
    select public.resolve_expected_payment_dates('2026-08-05')
  $q$);

  perform public._assert_denied('pm1 cannot attach a document to another property', $q$
    insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
    values ('property', 'aaaaaaaa-0000-0000-0000-000000000002', 'f1', 'x.pdf',
            '33333333-3333-3333-3333-333333333333')
  $q$);

  perform public._assert_rows('pm1 can attach a document to their own property', $q$
    insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
    values ('property', 'aaaaaaaa-0000-0000-0000-000000000001', 'f2', 'ok.pdf',
            '33333333-3333-3333-3333-333333333333')
  $q$, 1);

  -- A TENANT document, so the "pm2 still cannot see that tenant's documents"
  -- control below is about tenant scope rather than property scope. Without a
  -- tenant-type row in the fixture that assertion counts zero either way and
  -- guards nothing — which is what it did before 20260810000100 made the
  -- distinction load-bearing.
  perform public._assert_rows('pm1 can attach a document to their own tenant', $q$
    insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
    values ('tenant', 'cccccccc-0000-0000-0000-000000000001', 'f3', 'pan.pdf',
            '33333333-3333-3333-3333-333333333333')
  $q$, 1);

  /*
   * Correcting a charge amount is a manager's to make.
   *
   * lease_charges_update has always allowed it (20260731000400:659-669) — what
   * was missing was any control in the app that issued the UPDATE, so the only
   * route to a corrected figure was Remove-and-re-add, and Remove is owner-only.
   * Asserted here so the capability the panel now depends on cannot be narrowed
   * to owner-only without this failing.
   */
  perform public._assert_rows('pm1 can add a charge to their own lease', $q$
    insert into public.lease_charges (lease_id, name, category, amount, start_month)
    values ('dddddddd-0000-0000-0000-000000000001', 'CAM', 'cam', 2000, '2026-08-01')
  $q$, 1);

  perform public._assert_rows('pm1 can correct that charge''s amount', $q$
    update public.lease_charges set amount = 20000
     where lease_id = 'dddddddd-0000-0000-0000-000000000001' and name = 'CAM'
     returning id
  $q$, 1);

  -- And deleting it is still not theirs to do: ASSUMPTIONS 2.6c draws the line
  -- at removing money from a balance, not at correcting a figure. A DELETE the
  -- USING clause filters out is zero rows, not an error.
  perform public._assert_no_rows('but not delete it', $q$
    delete from public.lease_charges
     where lease_id = 'dddddddd-0000-0000-0000-000000000001' and name = 'CAM'
     returning id
  $q$);

  -- USING-clause denials are silent: the statement simply matches nothing.
  perform public._assert_no_rows('pm1 update of another lease matches no rows', $q$
    update public.leases set expected_payment_date = '2026-09-09'
    where id = 'dddddddd-0000-0000-0000-000000000002'
  $q$);

  perform public._assert_no_rows('pm1 cannot delete payments', $q$
    delete from public.payments
  $q$);
end $$;


\echo ''
\echo '=== property_manager 2 (assigned to BKC Tower only) ==============='
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true); end $$;

do $$
declare v_n int;
begin
  select count(*) into v_n from public.properties p
    where p.id = 'aaaaaaaa-0000-0000-0000-000000000002';
  perform public._assert_num('pm2 sees their own property', v_n, 1);

  select count(*) into v_n from public.properties;
  perform public._assert_num('pm2 sees exactly 1 property', v_n, 1);

  -- Inverted by 20260810000100: the owner's decision is that every manager can
  -- see every tenant, so that a tenant may hold agreements under more than one
  -- manager. What follows are the controls proving that is ALL it opened.
  select count(*) into v_n from public.tenants t
    where t.id = 'cccccccc-0000-0000-0000-000000000001';
  perform public._assert_num('pm2 can see the other manager''s tenant', v_n, 1);

  -- Seeing the row is not reaching the person. The name and number come back
  -- real — asserted so a future masked-column implementation cannot pass this
  -- by returning a blank row.
  perform public._assert_text(
    'pm2 sees that tenant''s real name',
    (select t.name from public.tenants t
      where t.id = 'cccccccc-0000-0000-0000-000000000001'),
    'Anil Sharma');

  -- THE CONTROL for the document boundary. my_tenant_ids() was deliberately
  -- left alone, so documents_select still refuses. If someone "simplifies" the
  -- change by widening my_tenant_ids() instead of tenants_select, this is the
  -- assertion that fails — and it is the whole point of the narrow version.
  select count(*) into v_n from public.documents;
  perform public._assert_num('pm2 still cannot see that tenant''s documents', v_n, 0);

  -- THE CONTROL for editing. tenants_update is untouched, and a row the USING
  -- clause filters out is zero rows rather than an error — hence _assert_no_rows
  -- and not _assert_denied (00_test_helpers.sql:50-53).
  perform public._assert_no_rows(
    'pm2 cannot edit that tenant',
    $q$update public.tenants set phone = '+919990009999'
        where id = 'cccccccc-0000-0000-0000-000000000001' returning id$q$);

  -- And the control that it did not carry the agreements with it.
  select count(*) into v_n from public.leases l
    where l.tenant_id = 'cccccccc-0000-0000-0000-000000000001';
  perform public._assert_num('pm2 cannot see that tenant''s leases', v_n, 0);

  select count(*) into v_n from public.payments;
  perform public._assert_num('pm2 cannot see the other manager''s payments', v_n, 0);
end $$;


\echo ''
\echo '=== accountant (portfolio-wide read, no writes) ==================='
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;

do $$
declare v_n int;
begin
  perform public._assert_text('accountant my_role()', public.my_role()::text, 'accountant');

  select count(*) into v_n from public.properties;
  perform public._assert_num('accountant sees the whole portfolio', v_n, 2);
  select count(*) into v_n from public.leases;
  perform public._assert_num('accountant sees all leases', v_n, 2);
  select count(*) into v_n from public.tenants;
  perform public._assert_num('accountant sees all tenants', v_n, 2);
  select count(*) into v_n from public.payments;
  perform public._assert_num('accountant sees all payments', v_n, 1);
  -- Lease 1 was part-paid above and given an expected payment date of
  -- 2026-08-05, so it is correctly suppressed until that date arrives; only
  -- lease 2 is still to be chased today.
  select count(*) into v_n from public.get_follow_up_today('2026-07-30');
  perform public._assert_num('accountant follow-up list covers the portfolio', v_n, 1);
  select count(*) into v_n from public.get_follow_up_today('2026-07-30') f
    where f.lease_id = 'dddddddd-0000-0000-0000-000000000002';
  perform public._assert_num('accountant sees the other manager''s overdue lease', v_n, 1);
  select count(*) into v_n from public.get_follow_up_today('2026-08-06') f
    where f.lease_id = 'dddddddd-0000-0000-0000-000000000001';
  perform public._assert_num('lease 1 reappears once its expected date passes', v_n, 1);

  select count(*) into v_n from public.property_assignments;
  perform public._assert_num('accountant cannot read the assignment mapping', v_n, 0);
  select count(*) into v_n from public.audit_log;
  perform public._assert_num('accountant cannot read the audit log', v_n, 0);

  perform public._assert('accountant can read any lease balance',
    public.get_lease_balance('dddddddd-0000-0000-0000-000000000002', '2026-07-30') is not null);
end $$;

do $$
begin
  perform public._assert_denied('accountant cannot log a payment', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 500, '2026-07-30', 'Cash',
            '22222222-2222-2222-2222-222222222222')
  $q$);

  perform public._assert_denied('accountant cannot create a property', $q$
    insert into public.properties (name, type) values ('X', 'residential')
  $q$);

  perform public._assert_no_rows('accountant cannot change a lease', $q$
    update public.leases set expected_payment_date = '2026-08-08'
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$);

  perform public._assert_no_rows('accountant cannot delete a payment', $q$
    delete from public.payments
  $q$);
end $$;


\echo ''
\echo '=== owner_admin (full access) ====================================='
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare v_n int;
begin
  perform public._assert_text('owner_admin my_role()', public.my_role()::text, 'owner_admin');

  select count(*) into v_n from public.properties;
  perform public._assert_num('owner_admin sees all properties', v_n, 2);
  select count(*) into v_n from public.property_assignments;
  perform public._assert_num('owner_admin reads the assignment mapping', v_n, 2);
  select count(*) into v_n from public.profiles;
  perform public._assert_num('owner_admin reads all profiles', v_n, 4);
  select count(*) into v_n from public.audit_log;
  perform public._assert('owner_admin reads the audit log', v_n > 0, format('rows=%s', v_n));

  perform public._assert_rows('owner_admin can create a property', $q$
    insert into public.properties (name, type) values ('New Wing', 'industrial')
  $q$, 1);

  perform public._assert_rows('owner_admin can change the commercial terms', $q$
    update public.leases set deposit = 55000
    where id = 'dddddddd-0000-0000-0000-000000000001'
  $q$, 1);

  perform public._assert_rows('owner_admin can assign a property to a manager', $q$
    insert into public.property_assignments (user_id, property_id)
    values ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-000000000002')
  $q$, 1);

  perform public._assert_rows('owner_admin can revoke an assignment', $q$
    delete from public.property_assignments
    where user_id = '33333333-3333-3333-3333-333333333333'
      and property_id = 'aaaaaaaa-0000-0000-0000-000000000002'
  $q$, 1);

  perform public._assert_rows('owner_admin can correct a payment', $q$
    delete from public.payments
  $q$, 1);

  -- The scheduled jobs are not reachable over the API by anyone, including
  -- owner_admin: EXECUTE is revoked from the authenticated role. A backfill is
  -- run from the SQL editor as the database owner instead.
  perform public._assert_denied('even owner_admin cannot call the job over the API', $q$
    select public.generate_rent_dues('2026-08-05')
  $q$);
end $$;


\echo ''
\echo '=== revoked manager (assignments removed) ========================='
reset role;
delete from public.property_assignments
  where user_id = '33333333-3333-3333-3333-333333333333';

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_n int;
begin
  select count(*) into v_n from public.properties;
  perform public._assert_num('revoked manager sees no properties', v_n, 0);
  select count(*) into v_n from public.leases;
  perform public._assert_num('revoked manager sees no leases', v_n, 0);
  /*
   * Inverted by 20260810000100, and worth being precise about what this block
   * models: it deletes property ASSIGNMENTS. The profile is untouched, so this
   * user is still serving staff — they simply have no buildings today. Under the
   * owner's decision they keep the directory, which is what lets somebody hand
   * them a property tomorrow and have them place a tenant on it immediately.
   *
   * Real revocation is `access_revoked_at`, a different mechanism with a
   * different block (see "a still-valid token stops working" below). That is
   * where the tenant list must come back empty, and where the assertion proving
   * this policy resolves through current_actor() now lives.
   *
   * The properties/leases/documents assertions around this one are the controls:
   * losing every assignment still takes away everything hanging off a property.
   */
  select count(*) into v_n from public.tenants;
  perform public._assert_num('a manager with no assignments still sees the directory', v_n, 2);
  select count(*) into v_n from public.documents;
  perform public._assert_num('revoked manager sees no documents', v_n, 0);
  select count(*) into v_n from public.get_follow_up_today('2026-07-30');
  perform public._assert_num('revoked manager has an empty follow-up list', v_n, 0);
  perform public._assert('revoked manager gets null for a former lease',
    public.get_lease_balance('dddddddd-0000-0000-0000-000000000001', '2026-07-30') is null);
end $$;


\echo ''
\echo '=== a signed-in user with no profile row ========================='
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '99999999-9999-9999-9999-999999999999', true); end $$;

do $$
declare v_n int;
begin
  perform public._assert('profileless user has no role', public.my_role() is null);
  select count(*) into v_n from public.properties;
  perform public._assert_num('profileless user sees no properties', v_n, 0);
  select count(*) into v_n from public.leases;
  perform public._assert_num('profileless user sees no leases', v_n, 0);
  perform public._assert_denied('profileless user cannot create their own profile', $q$
    insert into public.profiles (id, role, name)
    values ('99999999-9999-9999-9999-999999999999', 'owner_admin', 'Self Promoted')
  $q$);
end $$;


\echo ''
\echo '=== set_property_assignments (atomic replacement) ================'
-- The Staff screen used to DELETE then INSERT as two separate calls, so a failure
-- in between left a manager with no assignments at all. This must be all-or-nothing.
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare v_n int;
begin
  -- Grant two, then replace with one, then clear.
  v_n := public.set_property_assignments('33333333-3333-3333-3333-333333333333',
           array['aaaaaaaa-0000-0000-0000-000000000001',
                 'aaaaaaaa-0000-0000-0000-000000000002']::uuid[]);
  perform public._assert_num('spa owner_admin can assign two properties', v_n, 2);

  v_n := public.set_property_assignments('33333333-3333-3333-3333-333333333333',
           array['aaaaaaaa-0000-0000-0000-000000000002']::uuid[]);
  perform public._assert_num('spa replacing narrows to one', v_n, 1);
  perform public._assert('spa the replaced-out property is gone',
    not exists (select 1 from public.property_assignments pa
                where pa.user_id = '33333333-3333-3333-3333-333333333333'
                  and pa.property_id = 'aaaaaaaa-0000-0000-0000-000000000001'));

  -- Duplicates in the input must not blow up on the composite primary key.
  v_n := public.set_property_assignments('33333333-3333-3333-3333-333333333333',
           array['aaaaaaaa-0000-0000-0000-000000000001',
                 'aaaaaaaa-0000-0000-0000-000000000001']::uuid[]);
  perform public._assert_num('spa duplicate ids collapse to one row', v_n, 1);

  v_n := public.set_property_assignments('33333333-3333-3333-3333-333333333333',
           array[]::uuid[]);
  perform public._assert_num('spa an empty set revokes everything', v_n, 0);

  v_n := public.set_property_assignments('33333333-3333-3333-3333-333333333333', null);
  perform public._assert_num('spa null is treated as an empty set', v_n, 0);
end $$;

-- Atomicity: a bad property id must roll the delete back with it.
do $$
declare v_before int; v_after int;
begin
  perform public.set_property_assignments('33333333-3333-3333-3333-333333333333',
    array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[]);

  select count(*) into v_before from public.property_assignments
   where user_id = '33333333-3333-3333-3333-333333333333';
  perform public._assert_num('spa one assignment in place before the failure', v_before, 1);

  -- A property id that does not exist violates the foreign key, which aborts the
  -- whole function — including the DELETE that ran first.
  begin
    perform public.set_property_assignments('33333333-3333-3333-3333-333333333333',
      array['dddddddd-dead-dead-dead-deaddeaddead']::uuid[]);
    raise exception 'spa FAILED: a bad property id was accepted';
  exception
    when foreign_key_violation then null;
  end;

  select count(*) into v_after from public.property_assignments
   where user_id = '33333333-3333-3333-3333-333333333333';
  perform public._assert_num('spa the existing assignment survived the failed replace',
    v_after, 1);
end $$;

-- Only owner_admin may call it, whichever role is asking.
reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;
do $$
begin
  perform public._assert_denied('spa a property manager cannot reassign themselves', $q$
    select public.set_property_assignments('33333333-3333-3333-3333-333333333333',
      array['aaaaaaaa-0000-0000-0000-000000000002']::uuid[])
  $q$);
end $$;

reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;
do $$
begin
  perform public._assert_denied('spa the accountant cannot reassign anyone', $q$
    select public.set_property_assignments('33333333-3333-3333-3333-333333333333',
      array['aaaaaaaa-0000-0000-0000-000000000002']::uuid[])
  $q$);
end $$;

reset role;
set local role anon;
do $$
begin
  perform public._assert_denied('spa anon cannot call it at all', $q$
    select public.set_property_assignments('33333333-3333-3333-3333-333333333333',
      array[]::uuid[])
  $q$);
end $$;
reset role;

-- Leave pm1 back on their original single property for the sections that follow.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
do $$
begin
  perform public.set_property_assignments('33333333-3333-3333-3333-333333333333',
    array['aaaaaaaa-0000-0000-0000-000000000001']::uuid[]);
end $$;
reset role;


\echo ''
\echo '=== every insert the app makes, with RETURNING ==================='
-- This defect has now shipped twice: a SELECT policy phrased on the row's own id
-- and resolved through a helper that reads the same table. It is unsatisfiable
-- during INSERT ... RETURNING, because a STABLE function runs against the
-- snapshot from the start of the command and cannot see the tuple that command
-- is writing. The insert succeeds, the RETURNING is refused, and the user is
-- told they do not have permission to do something they just did.
--
-- Leases in 20260730000700, properties in 20260803000400. Both times the plain
-- insert was fine and only RETURNING failed, and both times the tests missed it
-- because they asserted with a plain insert. So: every table the app writes to,
-- inserted the way the app inserts, with the clause that matters.
--
-- If you add a table, add it here. The cost is four lines and it is the only
-- check that would have caught either bug.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare
  v_prop uuid; v_unit uuid; v_tenant uuid; v_lease uuid; v_id uuid;
begin
  insert into public.properties (name, type, address)
  values ('Returning House', 'residential', '9 Test Road')
  returning id into v_prop;
  perform public._assert('a property comes back from its own insert', v_prop is not null);

  insert into public.units (property_id, label) values (v_prop, 'Flat R')
  returning id into v_unit;
  perform public._assert('a unit comes back', v_unit is not null);

  insert into public.tenants (name, phone) values ('Returning Tenant', '+919812300955')
  returning id into v_tenant;
  perform public._assert('a tenant comes back', v_tenant is not null);

  insert into public.leases (unit_id, tenant_id, due_day)
  values (v_unit, v_tenant, 5)
  returning id into v_lease;
  perform public._assert('a lease comes back', v_lease is not null);

  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
  values (v_lease, '2026-06-01', '2026-06-30', '2026-06-05', 25000, 'rent')
  returning id into v_id;
  perform public._assert('a legacy ledger due comes back', v_id is not null);

  insert into public.rent_periods (lease_id, period_start, period_end, due_date)
  values (v_lease, '2026-06-01', '2026-06-30', '2026-06-05')
  returning id into v_id;
  perform public._assert('a rent reminder comes back from the owner insert', v_id is not null);

  insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
  values (v_lease, 5000, current_date, 'UPI', '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a payment comes back', v_id is not null);

  -- The actor columns are set by the app, not defaulted in the database, and the
  -- insert policies require them to be the caller. Passing them here is what the
  -- app does, so the test exercises the real shape.
  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit, recorded_by)
  values (v_lease, '2026-06-01', '2026-06-30', 100, 200, 11,
          '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a meter reading comes back', v_id is not null);

  insert into public.lease_charges (lease_id, name, category, amount, start_month, created_by)
  values (v_lease, 'CAM', 'cam', 1000, '2026-06-01',
          '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a charge rule comes back', v_id is not null);

  insert into public.lease_parties (lease_id, role, name, phone, created_by)
  values (v_lease, 'guarantor', 'Returning Guarantor', '+919812300956',
          '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a person on the agreement comes back', v_id is not null);

  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, recorded_by)
  values (v_lease, 'received', 50000, current_date,
          '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a deposit movement comes back', v_id is not null);

  insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
  values ('property', v_prop, 'drive-r1', 'agreement.pdf',
          '11111111-1111-1111-1111-111111111111')
  returning id into v_id;
  perform public._assert('a document comes back', v_id is not null);
end $$;
reset role;


\echo '=== value constraints (the API is reachable without the forms) ===='
-- The browser is not the only way in, so the checks the forms enforce have to hold
-- at the table too.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
begin
  perform public._assert_denied('a blank property name is rejected', $q$
    insert into public.properties (name, type) values ('   ', 'residential')
  $q$);

  perform public._assert_denied('a blank unit label is rejected', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000001', '')
  $q$);

  perform public._assert_denied('a blank tenant name is rejected', $q$
    insert into public.tenants (name, phone) values ('  ', '+919812345999')
  $q$);

  perform public._assert_denied('a blank payment mode is rejected', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 100, '2026-07-30', '',
            '11111111-1111-1111-1111-111111111111')
  $q$);

  perform public._assert_denied('a future payment date is rejected', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 100, current_date + 3, 'Cash',
            '11111111-1111-1111-1111-111111111111')
  $q$);

  perform public._assert_denied('a zero-amount payment is rejected', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 0, current_date, 'Cash',
            '11111111-1111-1111-1111-111111111111')
  $q$);

  perform public._assert_denied('a blank document file name is rejected', $q$
    insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
    values ('property', 'aaaaaaaa-0000-0000-0000-000000000001', 'f9', '  ',
            '11111111-1111-1111-1111-111111111111')
  $q$);

  -- Today's date must still be allowed: the constraint is <=, not <.
  perform public._assert_rows('a payment dated today is accepted', $q$
    insert into public.payments (lease_id, amount, paid_date, mode, logged_by)
    values ('dddddddd-0000-0000-0000-000000000001', 100, current_date, 'Cash',
            '11111111-1111-1111-1111-111111111111')
  $q$, 1);

  -- A unit of its own, because both seeded units already have a live agreement
  -- and a unit may only have one. This assertion is about the rent amount, not
  -- about occupancy.
  insert into public.units (id, property_id, label)
  values ('bbbbbbbb-0000-0000-0000-00000000000f',
          'aaaaaaaa-0000-0000-0000-000000000001', 'Flat 199');

  -- Zero rent stays legal on purpose: a rent-free fit-out period is a real thing.
  perform public._assert_rows('a zero-rent lease is still allowed', $q$
    insert into public.leases (unit_id, tenant_id, due_day)
    values ('bbbbbbbb-0000-0000-0000-00000000000f',
            'cccccccc-0000-0000-0000-000000000001', 5)
  $q$, 1);
end $$;
reset role;


\echo ''
\echo '=== rent reminders: read and tick boundaries ===================='
savepoint rent_reminder_scope;
-- Keep the other suites' fixture counts unchanged.
insert into public.property_assignments (user_id, property_id)
values ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-000000000001')
on conflict do nothing;
insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
values
  ('dddddddd-0000-0000-0000-000000000001', '2026-04-01', '2026-04-30', '2026-04-05', now()),
  ('dddddddd-0000-0000-0000-000000000001', '2026-05-01', '2026-05-31', '2026-05-05', null),
  ('dddddddd-0000-0000-0000-000000000002', '2026-04-01', '2026-04-30', '2026-04-05', now()),
  ('dddddddd-0000-0000-0000-000000000002', '2026-05-01', '2026-05-31', '2026-05-05', null),
  ('dddddddd-0000-0000-0000-000000000002', '2026-06-01', '2026-06-30', '2026-06-05', null);
insert into auth.users (id, email)
values ('99999999-9999-9999-9999-999999999998', 'profileless@example.test');
update public.profiles set access_revoked_at = now()
where id = '44444444-4444-4444-4444-444444444444';

set local role authenticated;
do $$
declare
  v_lease constant uuid := 'dddddddd-0000-0000-0000-000000000001';
  v_insert constant text := format($sql$
    insert into public.rent_periods (lease_id, period_start, period_end, due_date)
    values (%L, '2026-06-01', '2026-06-30', '2026-06-05')
  $sql$, v_lease);
  v_insert_new constant text := format($sql$
    insert into public.rent_periods (lease_id, period_start, period_end, due_date)
    values (%L, '2026-07-01', '2026-07-31', '2026-07-05')
  $sql$, v_lease);
  v_tick constant text := format($sql$
    update public.rent_periods set settled_at = now() where lease_id = %L and period_start = '2026-05-01'
  $sql$, v_lease);
  v_undo constant text := format($sql$
    update public.rent_periods set settled_at = null where lease_id = %L and period_start = '2026-04-01'
  $sql$, v_lease);
  v_delete constant text := format($sql$
    delete from public.rent_periods where lease_id = %L and period_start = '2026-06-01'
  $sql$, v_lease);
  r record;
begin
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  perform public._assert_num('owner sees both properties’ reminders',
    (select count(*) from public.rent_periods where lease_id in (v_lease, 'dddddddd-0000-0000-0000-000000000002')), 5);
  perform public._assert_rows('owner can add a reminder', v_insert, 1);
  perform public._assert_rows('owner can tick a reminder', v_tick, 1);
  perform public._assert_rows('owner can undo a tick', v_undo, 1);
  -- Restore the month state before testing manager permissions below.
  update public.rent_periods set settled_at = now() where lease_id = v_lease and period_start = '2026-04-01';
  update public.rent_periods set settled_at = null where lease_id = v_lease and period_start = '2026-05-01';

  for r in select * from (values
    ('accountant', '22222222-2222-2222-2222-222222222222', 6),
    ('revoked manager', '44444444-4444-4444-4444-444444444444', 0),
    ('signed-in user without profile', '99999999-9999-9999-9999-999999999998', 0)
  ) as roles(label, uid, visible)
  loop
    perform set_config('request.jwt.claim.sub', r.uid, true);
    perform public._assert_num(r.label || ': reminder visibility',
      (select count(*) from public.rent_periods where lease_id in (v_lease, 'dddddddd-0000-0000-0000-000000000002')), r.visible);
    perform public._assert_denied(r.label || ': cannot insert a reminder', v_insert_new);
    perform public._assert_no_rows(r.label || ': cannot tick', v_tick);
    perform public._assert_no_rows(r.label || ': cannot undo', v_undo);
    perform public._assert_no_rows(r.label || ': cannot delete', v_delete);
  end loop;

  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
  perform public._assert_num('assigned manager sees the reminders for their property',
    (select count(*) from public.rent_periods where lease_id = v_lease), 3);
  perform public._assert_num('manager of another property cannot see its reminder',
    (select count(*) from public.rent_periods where lease_id = 'dddddddd-0000-0000-0000-000000000002'), 0);
  perform public._assert_denied('assigned manager cannot add a reminder', v_insert_new);
  perform public._assert_rows('assigned manager can tick', v_tick, 1);
  perform public._assert_denied('assigned manager cannot undo a tick', v_undo);
  perform public._assert_no_rows('assigned manager cannot delete', v_delete);
  perform public._assert_denied('out-of-scope manager cannot add a reminder',
    replace(v_insert_new, v_lease::text, 'dddddddd-0000-0000-0000-000000000002'));
  perform public._assert_no_rows('out-of-scope manager cannot tick',
    replace(v_tick, v_lease::text, 'dddddddd-0000-0000-0000-000000000002'));
  perform public._assert_no_rows('out-of-scope manager cannot undo a tick',
    replace(v_undo, v_lease::text, 'dddddddd-0000-0000-0000-000000000002'));
  perform public._assert_no_rows('out-of-scope manager cannot delete',
    replace(v_delete, v_lease::text, 'dddddddd-0000-0000-0000-000000000002'));

  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  perform public._assert_rows('owner can delete a reminder', v_delete, 1);
end $$;

reset role;
set local role anon;
do $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform public._assert_denied('anon cannot read reminders', 'select count(*) from public.rent_periods');
  perform public._assert_denied('anon cannot insert a reminder', $sql$
    insert into public.rent_periods (lease_id, period_start, period_end, due_date)
    values ('dddddddd-0000-0000-0000-000000000001', '2026-07-01', '2026-07-31', '2026-07-05')
  $sql$);
  perform public._assert_denied('anon cannot tick', 'update public.rent_periods set settled_at = now() where settled_at is null');
  perform public._assert_denied('anon cannot undo', 'update public.rent_periods set settled_at = null where settled_at is not null');
  perform public._assert_denied('anon cannot delete', 'delete from public.rent_periods');
end $$;
rollback to savepoint rent_reminder_scope;


\echo ''
\echo '=== service_role (the secret key) ================================'
-- service_role bypasses RLS by design, but it still needs SQL-level table
-- privileges — and those come from an explicit GRANT in the RLS migration, not
-- from Supabase default privileges. Omitting that grant is exactly the bug this
-- section exists to catch: every service-key call failed with
-- "permission denied for table profiles" while every policy looked correct.
--
-- If a SELECT privilege is missing, the loop below raises the permission error
-- itself, which is the signal we want.
reset role;

-- An auth user for the profile insert below to point at, created as the owner
-- since service_role has no business writing to the auth schema.
insert into auth.users (id, email)
values ('55555555-5555-5555-5555-555555555555', 'seeded@example.test');

set local role service_role;

do $$
declare
  v_table text;
  v_n     int;
  v_read  int := 0;
begin
  foreach v_table in array array[
    'profiles', 'properties', 'units', 'tenants', 'leases', 'rent_dues',
    'payments', 'expected_payment_history', 'documents', 'property_assignments',
    'audit_log',
    'electricity_readings',
    'lease_parties',
    'deposit_entries',
    'lease_charges',
    'rent_periods'
  ]
  loop
    execute format('select count(*) from public.%I', v_table) into v_n;
    v_read := v_read + 1;
  end loop;

  perform public._assert_num('service_role can read every table', v_read, 16);

  -- Bypassing RLS means it sees the whole portfolio regardless of assignments.
  select count(*) into v_n from public.profiles;
  perform public._assert_num('service_role sees all staff profiles', v_n, 4);
  select count(*) into v_n from public.property_assignments;
  perform public._assert('service_role can read the assignment mapping', v_n >= 0);
end $$;

-- The three writes the app and the local seed script actually depend on.
do $$
begin
  -- Upload route: writes back a lazily created Drive folder id, which a property
  -- manager has no grant for.
  perform public._assert_rows('service_role can write back a Drive folder id', $q$
    update public.properties set drive_folder_id = 'folder-abc'
    where id = 'aaaaaaaa-0000-0000-0000-000000000001'
  $q$, 1);

  -- seed-local-users.mjs: creates profiles and assignments.
  perform public._assert_rows('service_role can insert a profile', $q$
    insert into public.profiles (id, role, name)
    values ('55555555-5555-5555-5555-555555555555', 'property_manager', 'Seeded Manager')
  $q$, 1);

  perform public._assert_rows('service_role can assign a property', $q$
    insert into public.property_assignments (user_id, property_id)
    values ('55555555-5555-5555-5555-555555555555', 'aaaaaaaa-0000-0000-0000-000000000001')
  $q$, 1);

  perform public._assert_rows('service_role can clear assignments', $q$
    delete from public.property_assignments
    where user_id = '55555555-5555-5555-5555-555555555555'
  $q$, 1);

  -- Generation is reachable with the secret key, because a missed cron night has
  -- to be repairable from the application (20260804000100). It is still behind
  -- requireOwnerAdmin() in the server action, and still shut to a browser
  -- session — the assertion for that is in the grant-surface block below.
  perform public._assert('service_role can run the rent-due generation job for a backfill',
    has_function_privilege('service_role', 'public.generate_rent_dues(date, int, date)'::regprocedure, 'execute'));

  -- The resolution job stays owner-only. Nothing in the application needs to
  -- call it, so nothing should be able to.
  perform public._assert_denied('service_role cannot run the resolution job', $q$
    select public.resolve_expected_payment_dates('2026-08-05')
  $q$);
end $$;


\echo ''
\echo '=== anon (publishable key, no session) ==========================='
reset role;
set local role anon;

do $$
begin
  perform public._assert_denied('anon cannot read properties',
    'select count(*) from public.properties');
  perform public._assert_denied('anon cannot read leases',
    'select count(*) from public.leases');
  perform public._assert_denied('anon cannot read tenants',
    'select count(*) from public.tenants');
  perform public._assert_denied('anon cannot read payments',
    'select count(*) from public.payments');
  perform public._assert_denied('anon cannot call the follow-up list',
    'select count(*) from public.get_follow_up_today(''2026-07-30'')');
  perform public._assert_denied('anon cannot call the rent-due generation job',
    'select public.generate_rent_dues(''2026-08-05'')');
  perform public._assert_denied('anon cannot call the resolution job',
    'select public.resolve_expected_payment_dates(''2026-08-05'')');
end $$;

reset role;

\echo ''
\echo '=== anon can execute nothing in this schema ======================'
-- Postgres grants EXECUTE to PUBLIC on every new function, and anon inherits
-- PUBLIC — so each migration that adds a function reopens what an earlier one
-- closed unless it revokes explicitly. This asserts the invariant instead of
-- trusting each migration to remember: if a future function arrives without
-- being named in the allow-list in 20260802000200, this fails.
--
-- Phrased over EVERY function rather than just the SECURITY DEFINER ones,
-- because a SECURITY INVOKER function reachable by anon is equally wrong: it
-- would run with anon's privileges, and anon has no table access at all (5.7).
reset role;
do $$
declare
  leaked text;
begin
  select string_agg(p.oid::regprocedure::text, ', ' order by p.proname)
    into leaked
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and has_function_privilege('anon', p.oid, 'execute')
    -- The `_`-prefixed assertion and fixture helpers are created by
    -- 00_test_helpers.sql, after the migrations, and dropped again by
    -- 99_drop_test_helpers.sql. They are never present in a real database, so
    -- holding them to the schema's privilege rule would only be testing the
    -- test harness.
    and left(p.proname, 1) <> '_';

  perform public._assert(
    'anon cannot execute any function in public',
    leaked is null,
    coalesce(leaked, ''));
end $$;

-- The sweep above is a statement about today. This is a statement about
-- tomorrow: a function added by the next migration must arrive closed, without
-- anybody remembering to revoke it.
--
-- Deliberately not `_`-prefixed, so the sweep above sees it too — if the default
-- ever stops working, both assertions fail rather than only this one.
reset role;
create function public.probe_new_function_is_closed() returns int
  language sql security definer set search_path = public, pg_temp as $probe$ select 1 $probe$;

do $$
begin
  perform public._assert('a newly created function is closed to anon',
    not has_function_privilege('anon', 'public.probe_new_function_is_closed()'::regprocedure, 'execute'));
  perform public._assert('and to authenticated, until somebody says otherwise',
    not has_function_privilege('authenticated', 'public.probe_new_function_is_closed()'::regprocedure, 'execute'));

  -- And the default does not make the schema unusable: an explicit grant still
  -- opens exactly one door and no others.
  grant execute on function public.probe_new_function_is_closed() to authenticated;
  perform public._assert('an explicit grant still works on top of it',
    has_function_privilege('authenticated', 'public.probe_new_function_is_closed()'::regprocedure, 'execute'));
  perform public._assert('and does not carry anon in with it',
    not has_function_privilege('anon', 'public.probe_new_function_is_closed()'::regprocedure, 'execute'));
end $$;

drop function public.probe_new_function_is_closed();

do $$
declare
  n int;
begin
  -- And the ones authenticated genuinely needs are still reachable, so the
  -- sweep above cannot pass by having revoked everything from everybody.
  select count(*) into n
  from unnest(array[
    'public.my_role()',
    'public.get_lease_balance(uuid, date, integer)',
    'public.get_follow_up_today(date)',
    'public.get_tenant_directory()',
    'public.get_unit_directory(uuid)',
    'public.get_expiring_soon(integer, date)',
    'public.get_lease_deposit(uuid)',
    'public.get_lease_page(uuid, integer, integer, integer, integer)',
    'public.get_tenant_page(uuid)',
    'public.get_property_month_sheet(uuid, date)',
    'public.get_tenant_statement(uuid, date)',
    'public.set_property_assignments(uuid, uuid[])',
    'public.rent_generation_health(date)',
    -- Added by 20260810000100. tenant_lease_totals() backs the "agreements you
    -- cannot see" count on the tenant screens; is_my_tenant() lets the upload
    -- route refuse before it touches Google Drive.
    'public.tenant_lease_totals()',
    'public.is_my_tenant(uuid)'
  ]) sig
  where has_function_privilege('authenticated', sig::regprocedure, 'execute');

  perform public._assert_num('authenticated keeps the functions the app calls', n, 15);

  -- A browser session still cannot run either scheduled job.
  perform public._assert('authenticated cannot run the rent-due job',
    not has_function_privilege('authenticated', 'public.generate_rent_dues(date, int, date)'::regprocedure, 'execute'));
  perform public._assert('authenticated cannot run the resolution job',
    not has_function_privilege('authenticated', 'public.resolve_expected_payment_dates(date)'::regprocedure, 'execute'));

  -- MED-19: the internal tenant-id helpers are not part of the API surface.
  -- my_tenant_ids() is SECURITY DEFINER and calls them with the owner's
  -- privileges, so the policies that need them keep working.
  perform public._assert('leased_tenant_ids is not reachable by authenticated',
    not has_function_privilege('authenticated', 'public.leased_tenant_ids()'::regprocedure, 'execute'));
  perform public._assert('leased_tenant_ids is not reachable by service_role',
    not has_function_privilege('service_role', 'public.leased_tenant_ids()'::regprocedure, 'execute'));
  perform public._assert('my_leased_tenant_ids is not reachable by authenticated',
    not has_function_privilege('authenticated', 'public.my_leased_tenant_ids()'::regprocedure, 'execute'));
end $$;


\echo ''
\echo '=== documents can be maintained (HIGH-3) ========================='
-- `documents` had RLS on and no UPDATE policy at all, which means nobody, ever
-- — so expires_on could never be written and the whole document_expiry branch of
-- get_expiring_soon() was dead code that had never once fired.
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare v_doc uuid; v_n int;
begin
  insert into public.documents (entity_type, entity_id, drive_file_id, file_name, uploaded_by)
  values ('property', 'aaaaaaaa-0000-0000-0000-000000000001', 'drive-exp-1', 'agreement.pdf',
          '11111111-1111-1111-1111-111111111111')
  returning id into v_doc;

  perform public._assert_rows('owner can set a document expiry', format($q$
    update public.documents set expires_on = current_date + 20 where id = %L
  $q$, v_doc), 1);

  perform public._assert_rows('owner can rename a document', format($q$
    update public.documents set file_name = 'agreement-signed.pdf' where id = %L
  $q$, v_doc), 1);

  -- And the expiry feature actually fires now, which is the point of the policy.
  select count(*) into v_n
  from public.get_expiring_soon(30) e
  where e.kind = 'document_expiry';
  perform public._assert('an expiring document now reaches the Coming up list', v_n >= 1);

  -- What an update may NOT do: re-point the row at a different file or record.
  perform public._assert_denied('a document cannot be moved to another property', format($q$
    update public.documents set entity_id = 'aaaaaaaa-0000-0000-0000-000000000002' where id = %L
  $q$, v_doc));
  perform public._assert_denied('a document cannot be re-pointed at another Drive file', format($q$
    update public.documents set drive_file_id = 'drive-somebody-elses' where id = %L
  $q$, v_doc));
end $$;

reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;
do $$
begin
  perform public._assert_no_rows('a read-only accountant cannot touch a document', $q$
    update public.documents set expires_on = '2030-01-01'
    where drive_file_id = 'drive-exp-1'
  $q$);
end $$;

reset role;
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true); end $$;
do $$
begin
  perform public._assert_no_rows('a manager cannot touch another manager''s document', $q$
    update public.documents set expires_on = '2030-01-01'
    where drive_file_id = 'drive-exp-1'
  $q$);
end $$;
reset role;


\echo ''
\echo '=== revoking access bites immediately (HIGH-5) ==================='
-- Banning in GoTrue blocks sign-in, but PostgREST only checks the token's
-- signature and expiry — it never consults the ban list. So a revoked user kept
-- full access until their access token expired. The mitigation used to be
-- deleting their property assignments, which is both partial (it does nothing
-- for the two portfolio-wide roles) and destructive (nothing restores them).
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;
do $$
declare v_before int; v_after int; v_assign int;
begin
  select count(*) into v_before from public.properties;
  perform public._assert('the manager can see their properties to begin with', v_before > 0);

  -- Revoke, with the same still-valid token in hand.
  reset role;
  update public.profiles set access_revoked_at = now()
   where id = '33333333-3333-3333-3333-333333333333';
  set local role authenticated;

  select count(*) into v_after from public.properties;
  perform public._assert_num('a revoked user sees no properties', v_after, 0);
  perform public._assert_num('no units', (select count(*) from public.units), 0);
  perform public._assert_num('no leases', (select count(*) from public.leases), 0);
  perform public._assert_num('no payments', (select count(*) from public.payments), 0);
  /*
   * This one carries more weight since 20260810000100 than it looks. The new
   * tenants_select has only two disjuncts and the second is the whole directory,
   * so this assertion IS the proof that it resolves through current_actor()
   * rather than a bare auth.uid(). Written as `(select auth.uid()) is not null`
   * the policy would pass every other assertion in this file and hand the entire
   * tenant list — names, mobile numbers, email — to somebody whose access was
   * withdrawn, for as long as their already-issued token stayed valid. Which is
   * exactly the scenario this block exists to test.
   */
  perform public._assert_num('no tenants', (select count(*) from public.tenants), 0);
  perform public._assert_num('and nothing from tenant_lease_totals either',
    (select count(*) from public.tenant_lease_totals()), 0);
  perform public._assert_num('no documents', (select count(*) from public.documents), 0);
  perform public._assert_text('and no role at all', public.current_app_role()::text, null);

  -- The assignments survive, which is what makes reinstating them possible.
  reset role;
  select count(*) into v_assign from public.property_assignments
   where user_id = '33333333-3333-3333-3333-333333333333';
  perform public._assert('their property assignments are kept, not destroyed', v_assign > 0);

  update public.profiles set access_revoked_at = null
   where id = '33333333-3333-3333-3333-333333333333';
  set local role authenticated;

  select count(*) into v_after from public.properties;
  perform public._assert_num('reinstating restores exactly what they had', v_after, v_before);
end $$;
reset role;


\echo ''
\echo '=== a revoked owner loses portfolio-wide read too ================='
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
do $$
declare v_before int;
begin
  select count(*) into v_before from public.leases;
  perform public._assert('the owner can see leases to begin with', v_before > 0);

  reset role;
  update public.profiles set access_revoked_at = now()
   where id = '11111111-1111-1111-1111-111111111111';
  set local role authenticated;

  perform public._assert_num('a revoked owner sees no leases', (select count(*) from public.leases), 0);
  perform public._assert('and is no longer the owner', not public.is_owner_admin());
  perform public._assert('and has no portfolio-wide read', not public.has_portfolio_wide_read());

  reset role;
  update public.profiles set access_revoked_at = null
   where id = '11111111-1111-1111-1111-111111111111';
end $$;
reset role;


\echo ''
\echo '=== a unit label is unique within its property (MED-10) =========='
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
do $$
begin
  perform public._assert_denied('the same unit label twice in one property is refused', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000001', 'Flat 101')
  $q$);
  perform public._assert_denied('and case and spacing do not make it a different unit', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000001', '  flat 101 ')
  $q$);
  perform public._assert_rows('the same label in another property is fine', $q$
    insert into public.units (property_id, label)
    values ('aaaaaaaa-0000-0000-0000-000000000002', 'Flat 101')
  $q$, 1);
end $$;


\echo ''
\echo '=== a one-off charge has to be a real month, with a name ========='
do $$
begin
  perform public._assert_denied('a charge dated mid-month is refused', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
    values ('dddddddd-0000-0000-0000-000000000001', '2026-09-15', '2026-09-30', '2026-09-15',
            2500, 'charge', 'Repair')
  $q$);
  perform public._assert_denied('an unnamed charge is refused', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
    values ('dddddddd-0000-0000-0000-000000000001', '2026-09-01', '2026-09-30', '2026-09-05',
            2500, 'charge', '   ')
  $q$);
  perform public._assert_rows('a well-formed charge is accepted', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
    values ('dddddddd-0000-0000-0000-000000000001', '2026-09-01', '2026-09-30', '2026-09-05',
            2500, 'charge', 'Repair')
  $q$, 1);
end $$;


\echo ''
\echo '=== the balance breakdown is bounded (MED-16) ===================='
-- Not about access, so it runs as the owner of the tables: the claim is about
-- how much this function puts on the wire, which is the same for everybody.
reset role;
do $$
declare v_lease uuid; v_bal jsonb; i int;
begin
  v_lease := public._mk_lease('CAP', 10000, 5);
  for i in 0..59 loop
    perform public._mk_due(v_lease, ('2016-01-01'::date + (i || ' month')::interval)::date, 10000);
  end loop;

  v_bal := public.get_lease_balance(v_lease);
  perform public._assert_num('the default caps the ledger at 36 periods',
    jsonb_array_length(v_bal->'periods'), 36);
  perform public._assert_num('and says how many it left off',
    (v_bal->>'periods_omitted')::int, 24);
  perform public._assert_num('while the total still covers every period',
    (v_bal->>'total_due')::numeric, 600000);

  -- NULL means all of it. greatest(null, 0) is 0 in Postgres rather than null,
  -- so this case has to be spelled out — and if it ever regresses, the lease
  -- page silently starts reporting the wrong omitted count.
  v_bal := public.get_lease_balance(v_lease, current_date, null);
  perform public._assert_num('null asks for the whole ledger',
    jsonb_array_length(v_bal->'periods'), 60);
  perform public._assert_num('and nothing is reported as omitted',
    (v_bal->>'periods_omitted')::int, 0);

  -- get_lease_page must still see the true history to clamp against.
  v_bal := public.get_lease_page(v_lease);
  perform public._assert_num('the lease page still counts the whole history',
    ((v_bal->'balance')->>'periods_omitted')::int, 24);
end $$;


\echo ''
\echo '=== every table a manager can write is audited (MED-8) ==========='
do $$
declare v_missing text;
begin
  select string_agg(c.relname, ', ' order by c.relname) into v_missing
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r' and c.relrowsecurity
    and c.relname <> 'audit_log'
    and not exists (
      select 1 from pg_trigger t
      join pg_proc p on p.oid = t.tgfoid
      where t.tgrelid = c.oid and p.proname = 'audit_write' and not t.tgisinternal
    );
  perform public._assert('every RLS table except audit_log carries audit_write',
    v_missing is null, format('missing on: %s', v_missing));
end $$;

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;
do $$
declare v_n int;
begin
  update public.tenants set phone = '+919812345099'
   where id = 'cccccccc-0000-0000-0000-000000000001';

  reset role;
  select count(*) into v_n from public.audit_log
   where entity = 'tenants'
     and entity_id = 'cccccccc-0000-0000-0000-000000000001'
     and actor = '33333333-3333-3333-3333-333333333333';
  perform public._assert_num('changing a tenant''s number names who did it', v_n, 1);
end $$;
reset role;


\echo '=== complete assignment sets beyond the row cap ================='
insert into public.properties (id, name, type)
select ('f1000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid,
       'Staff fixture ' || n, 'residential'
from generate_series(1, 651) n;
insert into public.property_assignments (user_id, property_id)
select manager.id, p.id from public.properties p
cross join (values ('33333333-3333-3333-3333-333333333333'::uuid),
                   ('44444444-4444-4444-4444-444444444444'::uuid)) manager(id)
where p.name like 'Staff fixture %';

set local role authenticated;
do $$
declare
  v_manager constant uuid := '44444444-4444-4444-4444-444444444444';
  v_ids uuid[];
  v_before jsonb;
begin
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  -- Mirror the Staff read's stable page order. This manager's complete set
  -- straddles the first 1,000 rows and the subsequent page.
  with pages as (
    (select * from public.property_assignments order by user_id, property_id limit 1000)
    union all
    (select * from public.property_assignments order by user_id, property_id offset 1000)
  )
  select array_agg(property_id order by property_id) into v_ids from pages where user_id = v_manager;
  select jsonb_agg(to_jsonb(a) order by user_id, property_id) into v_before from public.property_assignments a;
  perform public._assert('fixture has more than 1,000 assignments', jsonb_array_length(v_before) > 1000);
  perform public._assert_num('unchanged set contains every assigned property',
    public.set_property_assignments(v_manager, v_ids), cardinality(v_ids));
  perform public._assert('saving the complete unchanged set preserves every assignment',
    (select jsonb_agg(to_jsonb(a) order by user_id, property_id) from public.property_assignments a) = v_before);
end $$;
reset role;


\echo ''
\echo '=== RLS / access-control suite passed ============================='

rollback;
