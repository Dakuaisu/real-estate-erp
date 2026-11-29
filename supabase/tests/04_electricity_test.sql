-- =============================================================================
-- 04_electricity_test.sql
--
-- Electricity is charged by writing a second rent_dues row for the period, so
-- the interesting assertions are not "is the multiplication right" but "does the
-- existing money machinery treat that row correctly": FIFO order within a
-- period, the follow-up list, the carried credit, and what happens when a
-- reading is corrected or removed.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@example.test'),
  ('22222222-2222-2222-2222-222222222222', 'accounts@example.test'),
  ('33333333-3333-3333-3333-333333333333', 'pm1@example.test');

insert into public.profiles (id, role, name, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin',      'Owner',      'owner@example.test'),
  ('22222222-2222-2222-2222-222222222222', 'accountant',       'Accountant', 'accounts@example.test'),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager',    'pm1@example.test');


\echo ''
\echo '=== the charge is derived, never typed ==========================='
do $$
declare
  v_lease uuid;
  v_read  uuid;
  v_row   record;
begin
  v_lease := public._mk_lease('E1', 50000, 5);
  update public.leases set electricity_rate = 13.00 where id = v_lease;

  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, '2026-06-01', '2026-06-30', 4210, 4390, 13.00)
  returning id into v_read;

  select * into v_row from public.electricity_readings where id = v_read;

  perform public._assert_num('units consumed = closing - opening', v_row.units_consumed, 180);
  perform public._assert_num('amount = units x rate',              v_row.amount,         2340);

  -- GENERATED ALWAYS: there is no code path that can store a contradicting total.
  perform public._assert_denied('the amount cannot be overridden', format($q$
    update public.electricity_readings set amount = 1 where id = %L
  $q$, v_read));

  perform public._assert_denied('a meter cannot run backwards', format($q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values (%L, '2026-07-01', '2026-07-31', 4390, 4200, 13.00)
  $q$, v_lease));

  perform public._assert_denied('a negative rate is rejected', format($q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values (%L, '2026-07-01', '2026-07-31', 4390, 4500, -1)
  $q$, v_lease));

  perform public._assert_denied('one reading per lease per month', format($q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values (%L, '2026-06-01', '2026-06-30', 1, 2, 13.00)
  $q$, v_lease));
end $$;


\echo ''
\echo '=== the reading mirrors into rent_dues ==========================='
do $$
declare
  v_lease uuid;
  v_read  uuid;
  v_n     int;
  v_due   record;
begin
  v_lease := public._mk_lease('E2', 50000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 50000);
  -- The REMINDER is what sync_electricity_due copies its due date from
  -- (20260822000760 §1), and it is raised on the 20th while this lease's
  -- due_day is the 5th. The gap is the whole point: with both on the 5th the
  -- assertion below cannot tell the reminder lookup from the due_day fallback,
  -- and passes even with the lookup deleted outright.
  perform public._mk_period(v_lease, '2026-06-01', 20);

  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, '2026-06-01', '2026-06-30', 1000, 1200, 10.00)
  returning id into v_read;

  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity';
  perform public._assert_num('an electricity due appears for the period', v_n, 1);

  select * into v_due from public.rent_dues
   where lease_id = v_lease and kind = 'electricity';
  perform public._assert_num('the due carries the calculated amount', v_due.amount, 2000);

  -- Both lines fall due on the same day, so the FIFO walk sees a stable order.
  -- Read from rent_periods: rent has not been a rent_dues row since
  -- 20260822000500, so comparing against one here compares against a row
  -- nothing in the code path reads.
  perform public._assert('electricity falls due with that month''s rent',
    v_due.due_date = (select due_date from public.rent_periods
                       where lease_id = v_lease and period_start = '2026-06-01'));

  -- Correcting a transposed digit must re-price the month, not add a second one.
  update public.electricity_readings set closing_reading = 1150 where id = v_read;
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity';
  perform public._assert_num('correcting a reading does not add a second due', v_n, 1);
  select * into v_due from public.rent_dues
   where lease_id = v_lease and kind = 'electricity';
  perform public._assert_num('correcting a reading re-prices the month', v_due.amount, 1500);

  -- Moving a reading to another month must not leave the old charge behind.
  update public.electricity_readings
     set period_start = '2026-07-01', period_end = '2026-07-31' where id = v_read;
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity' and period_start = '2026-06-01';
  perform public._assert_num('the old month''s charge is withdrawn', v_n, 0);
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity' and period_start = '2026-07-01';
  perform public._assert_num('the new month''s charge is raised', v_n, 1);

  -- With no rent row for July yet, the due date comes from the lease's due_day.
  select * into v_due from public.rent_dues
   where lease_id = v_lease and kind = 'electricity' and period_start = '2026-07-01';
  perform public._assert('a charge with no rent row still lands on the due day',
    v_due.due_date = date '2026-07-05');

  delete from public.electricity_readings where id = v_read;
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity';
  perform public._assert_num('deleting the reading withdraws the charge', v_n, 0);
end $$;


\echo ''
\echo '=== FIFO settles rent before electricity ========================='
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  v_p     jsonb;
begin
  v_lease := public._mk_lease('E3', 50000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 50000);

  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, '2026-06-01', '2026-06-30', 0, 500, 10.00);   -- 5,000

  v_bal := public.get_lease_balance(v_lease, '2026-07-30');
  perform public._assert_num('both lines are owed', (v_bal->>'total_outstanding')::numeric, 55000);
  perform public._assert_num('the period breakdown has two lines',
    jsonb_array_length(v_bal->'periods'), 2);

  v_p := (v_bal->'periods')->0;
  perform public._assert_text('rent is listed first', v_p->>'kind', 'rent');
  v_p := (v_bal->'periods')->1;
  perform public._assert_text('electricity is listed second', v_p->>'kind', 'electricity');

  -- A part payment that covers the rent exactly and nothing else.
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 50000, '2026-07-10', 'UPI');

  v_bal := public.get_lease_balance(v_lease, '2026-07-30');
  perform public._assert_num('only the electricity is left',
    (v_bal->>'total_outstanding')::numeric, 5000);
  perform public._assert_text('the rent line reads as paid',
    ((v_bal->'periods')->0)->>'status', 'paid');
  perform public._assert_text('the electricity line reads as unpaid',
    ((v_bal->'periods')->1)->>'status', 'unpaid');

  -- Overpay: the surplus becomes the usual carried credit, nothing special.
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 6000, '2026-07-11', 'Cash');

  v_bal := public.get_lease_balance(v_lease, '2026-07-30');
  perform public._assert_num('everything is settled', (v_bal->>'total_outstanding')::numeric, 0);
  perform public._assert_num('the surplus is carried as credit', (v_bal->>'credit')::numeric, 1000);

  -- The breakdown must be able to explain the charge, not just assert it.
  v_p := (v_bal->'periods')->1;
  perform public._assert_num('the electricity line shows the units',  (v_p->>'units_consumed')::numeric, 500);
  perform public._assert_num('the electricity line shows the rate',   (v_p->>'rate_per_unit')::numeric, 10);
  perform public._assert_num('the electricity line shows the opening',(v_p->>'opening_reading')::numeric, 0);
  perform public._assert_num('the electricity line shows the closing',(v_p->>'closing_reading')::numeric, 500);
end $$;


\echo ''
\echo '=== a tenant who owes only electricity is still chased ==========='
do $$
declare
  v_lease uuid;
  v_n     int;
  v_out   numeric;
begin
  v_lease := public._mk_lease('E4', 50000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 50000, '2026-06-05', 'UPI');       -- rent fully paid

  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, '2026-06-01', '2026-06-30', 0, 300, 12.00);   -- 3,600 still owed

  select count(*) into v_n from public.get_follow_up_today('2026-07-30') f
   where f.lease_id = v_lease;
  perform public._assert_num('the lease appears on the follow-up list', v_n, 1);

  select f.total_outstanding into v_out from public.get_follow_up_today('2026-07-30') f
   where f.lease_id = v_lease;
  perform public._assert_num('the amount to chase is the electricity', v_out, 3600);
end $$;


\echo ''
\echo '=== the two implementations still agree ========================='
-- get_lease_balance() walks row by row; get_follow_up_today() is set-based. They
-- must produce the same total and the same oldest-unpaid date on messy data, or
-- the home screen and the lease page contradict each other. This is the existing
-- cross-check from 01, re-run over leases that now carry both kinds of due.
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  r       record;
  v_i     int;
  v_open  numeric;
  v_close numeric;
begin
  for v_i in 1..25 loop
    v_lease := public._mk_lease('X' || v_i, (30000 + v_i * 700)::numeric, ((v_i % 28) + 1)::int);

    perform public._mk_due(v_lease, '2026-04-01', (20000 + v_i * 500)::numeric);
    perform public._mk_due(v_lease, '2026-05-01', (20000 + v_i * 300)::numeric);
    perform public._mk_due(v_lease, '2026-06-01', (20000 + v_i * 100)::numeric);

    -- Electricity on roughly two thirds of them, in varying months.
    if v_i % 3 <> 0 then
      v_open  := (v_i * 37)::numeric;
      v_close := v_open + (v_i * 11)::numeric;
      insert into public.electricity_readings
        (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
      values (v_lease, '2026-05-01', '2026-05-31', v_open, v_close, ((v_i % 9) + 4)::numeric);
    end if;
    if v_i % 4 = 0 then
      insert into public.electricity_readings
        (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
      values (v_lease, '2026-06-01', '2026-06-30', 0, (v_i * 13)::numeric, 9.50);
    end if;

    if v_i % 5 <> 0 then
      insert into public.payments (lease_id, amount, paid_date, mode)
      values (v_lease, (v_i * 2100)::numeric, '2026-06-20', 'UPI');
    end if;
    if v_i % 7 = 0 then
      insert into public.payments (lease_id, amount, paid_date, mode)
      values (v_lease, (v_i * 900)::numeric, '2026-07-02', 'Cash');
    end if;
  end loop;

  for r in select * from public.get_follow_up_today('2026-07-30') loop
    v_bal := public.get_lease_balance(r.lease_id, '2026-07-30');

    perform public._assert_num(
      'list total matches the FIFO walk for ' || r.lease_id::text,
      r.total_outstanding, (v_bal->>'total_outstanding')::numeric);

    perform public._assert(
      'list oldest-unpaid date matches the FIFO walk for ' || r.lease_id::text,
      r.oldest_unpaid_due_date is not distinct from (v_bal->>'oldest_unpaid_due_date')::date);
  end loop;
end $$;


\echo ''
\echo '=== the tenant directory agrees with the FIFO walk ==============='
do $$
declare
  v_l1 uuid; v_l2 uuid; v_t uuid; v_prop uuid;
  v_out numeric; v_n int;
begin
  -- One tenant, two flats: 5,000 in credit on one, 5,000 in arrears on the
  -- other. Netting those to zero would drop a real debt off the list.
  insert into public.properties (name, type) values ('Two Flat Co', 'residential')
    returning id into v_prop;
  insert into public.tenants (name, phone) values ('Split Tenant', '+919812345077')
    returning id into v_t;

  insert into public.units (property_id, label) values (v_prop, 'A');
  insert into public.leases (unit_id, tenant_id, due_day)
  values ((select id from public.units where property_id = v_prop and label = 'A'), v_t, 5)
  returning id into v_l1;

  insert into public.units (property_id, label) values (v_prop, 'B');
  insert into public.leases (unit_id, tenant_id, due_day)
  values ((select id from public.units where property_id = v_prop and label = 'B'), v_t, 5)
  returning id into v_l2;

  perform public._mk_due(v_l1, '2026-06-01', 10000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_l1, 15000, '2026-06-05', 'UPI');            -- 5,000 credit

  perform public._mk_due(v_l2, '2026-06-01', 10000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_l2, 5000, '2026-06-05', 'UPI');             -- 5,000 arrears

  select d.total_outstanding into v_out
    from public.get_tenant_directory() d where d.tenant_id = v_t;
  perform public._assert_num('credit on one lease does not cancel arrears on another',
    v_out, 5000);

  select d.lease_count into v_n
    from public.get_tenant_directory() d where d.tenant_id = v_t;
  perform public._assert_num('both leases are counted', v_n, 2);

  -- Electricity has to be inside that figure, not alongside it.
  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_l2, '2026-06-01', '2026-06-30', 0, 100, 8.00);   -- +800

  select d.total_outstanding into v_out
    from public.get_tenant_directory() d where d.tenant_id = v_t;
  perform public._assert_num('electricity is inside the directory figure', v_out, 5800);

  -- A tenant nobody has leased anything to yet still has to be findable.
  insert into public.tenants (name, phone) values ('Brand New', '+919812345078');
  select count(*) into v_n from public.get_tenant_directory() d
   where d.tenant_name = 'Brand New' and d.total_outstanding = 0 and d.lease_count = 0;
  perform public._assert_num('a tenant with no lease still appears', v_n, 1);
end $$;


\echo ''
\echo '=== who may record a reading ====================================='
-- Fixture with a real assignment, so the manager checks mean something.
insert into public.properties (id, name, type) values
  ('aaaaaaaa-0000-0000-0000-00000000000e', 'Powai Heights', 'residential');
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-00000000000e', 'aaaaaaaa-0000-0000-0000-00000000000e', 'Flat 1');
insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-00000000000e', 'Meter Tenant', '+919812345099');
insert into public.leases (id, unit_id, tenant_id, due_day, electricity_rate) values
  ('dddddddd-0000-0000-0000-00000000000e', 'bbbbbbbb-0000-0000-0000-00000000000e',
   'cccccccc-0000-0000-0000-00000000000e', 5, 11.00);
insert into public.property_assignments (user_id, property_id) values
  ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-00000000000e');

-- An unassigned lease for the negative cases.
insert into public.properties (id, name, type) values
  ('aaaaaaaa-0000-0000-0000-00000000000f', 'Elsewhere', 'residential');
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-00000000000f', 'aaaaaaaa-0000-0000-0000-00000000000f', 'Flat 9');
insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-00000000000f', 'Other Tenant', '+919812345098');
insert into public.leases (id, unit_id, tenant_id, due_day) values
  ('dddddddd-0000-0000-0000-00000000000f', 'bbbbbbbb-0000-0000-0000-00000000000f',
   'cccccccc-0000-0000-0000-00000000000f', 5);

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
declare v_n int;
begin
  perform public._assert_rows('a manager can record a reading on their own lease', $q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading,
       rate_per_unit, recorded_by)
    values ('dddddddd-0000-0000-0000-00000000000e', '2026-06-01', '2026-06-30',
            100, 260, 11.00, '33333333-3333-3333-3333-333333333333')
  $q$, 1);

  perform public._assert_denied('a manager cannot record one on another property', $q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading,
       rate_per_unit, recorded_by)
    values ('dddddddd-0000-0000-0000-00000000000f', '2026-06-01', '2026-06-30',
            0, 100, 11.00, '33333333-3333-3333-3333-333333333333')
  $q$);

  perform public._assert_denied('a manager cannot record one as somebody else', $q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading,
       rate_per_unit, recorded_by)
    values ('dddddddd-0000-0000-0000-00000000000e', '2026-07-01', '2026-07-31',
            260, 300, 11.00, '11111111-1111-1111-1111-111111111111')
  $q$);

  -- Deleting a reading removes money from the tenant's balance, so it is
  -- owner_admin-only. The USING clause simply matches nothing here.
  perform public._assert_no_rows('a manager cannot delete a reading', $q$
    delete from public.electricity_readings
    where lease_id = 'dddddddd-0000-0000-0000-00000000000e'
  $q$);

  select count(*) into v_n from public.electricity_readings;
  perform public._assert_num('a manager sees only their own readings', v_n, 1);
end $$;

do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;
do $$
declare v_n int;
begin
  select count(*) into v_n from public.electricity_readings
   where lease_id = 'dddddddd-0000-0000-0000-00000000000e';
  perform public._assert_num('the accountant can read the readings', v_n, 1);

  perform public._assert_denied('the accountant cannot record one', $q$
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading,
       rate_per_unit, recorded_by)
    values ('dddddddd-0000-0000-0000-00000000000e', '2026-08-01', '2026-08-31',
            300, 400, 11.00, '22222222-2222-2222-2222-222222222222')
  $q$);
end $$;

reset role;

\echo '=== moving a reading to another agreement takes its charge with it (MED-9) ==='
-- The cleanup branch used to fire only when period_start changed, but lease_id
-- is a writable, grantable column. Moving a reading left the first agreement
-- holding an electricity charge whose reading no longer existed — a permanently
-- inflated balance and a line on the lease page with blank meter figures.
do $$
declare
  v_a uuid; v_b uuid; v_n int; v_bal jsonb;
begin
  -- set_config(..., true) is transaction-local, so whichever claim the block
  -- above left behind is still in force. Say who this block is.
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_a := public._mk_lease('EM1', 10000, 5);
  v_b := public._mk_lease('EM2', 10000, 5);
  update public.leases set start_date = '2026-01-01', electricity_rate = 10
   where id in (v_a, v_b);

  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_a, '2026-06-01', '2026-06-30', 100, 200, 10);

  select count(*) into v_n from public.rent_dues where lease_id = v_a and kind = 'electricity';
  perform public._assert_num('the reading raises a charge on its own agreement', v_n, 1);

  update public.electricity_readings set lease_id = v_b where lease_id = v_a;

  select count(*) into v_n from public.rent_dues where lease_id = v_a and kind = 'electricity';
  perform public._assert_num('moving it leaves nothing stranded behind', v_n, 0);

  select count(*) into v_n from public.rent_dues where lease_id = v_b and kind = 'electricity';
  perform public._assert_num('and the charge lands on the agreement it moved to', v_n, 1);

  v_bal := public.get_lease_balance(v_a);
  perform public._assert_num('the old agreement owes nothing for electricity',
    (v_bal->>'total_due')::numeric, 0);

  -- The period_start case still works, which is what the branch did before.
  update public.electricity_readings
     set period_start = '2026-07-01', period_end = '2026-07-31' where lease_id = v_b;
  select count(*) into v_n from public.rent_dues
   where lease_id = v_b and kind = 'electricity' and period_start = '2026-06-01';
  perform public._assert_num('moving the month still clears the month it left', v_n, 0);
  select count(*) into v_n from public.rent_dues
   where lease_id = v_b and kind = 'electricity' and period_start = '2026-07-01';
  perform public._assert_num('and lands on the month it moved to', v_n, 1);
end $$;


\echo ''
\echo '=== electricity suite passed ====================================='


\echo ''

\echo ''
\echo '=== a reading belongs to a whole month (BUG-003) ================='
do $$
declare
  v_lease uuid; v_msg text; v_n int;
begin
  /*
   * A reading with a mid-month period_start was accepted, and
   * sync_electricity_due() copied that date into rent_dues — so the charge
   * counted towards what the tenant owed while the collection sheet and the
   * statement, which bucket by date_trunc('month', period_start), showed nothing
   * for it. Reproduced: 2,000 owed, July sheet showing electricity = null and
   * month_total = 0. The equivalent guard for one-off charges landed in
   * 20260804000500; the electricity path was left open.
   */
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  v_lease := public._mk_lease('ELM1', 20000, 5);
  update public.leases set electricity_rate = 10 where id = v_lease;

  begin
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values (v_lease, '2026-07-15', '2026-08-14', 1000, 1200, 10);
    perform public._assert('a mid-month reading is refused', false, 'it was accepted');
  exception when check_violation then
    v_msg := sqlerrm;
    perform public._assert('a mid-month reading is refused',
      v_msg like '%electricity_readings_month_chk%', v_msg);
  end;

  -- A period_end that is not the month's last day means the same thing is wrong.
  begin
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values (v_lease, '2026-07-01', '2026-07-20', 1000, 1200, 10);
    perform public._assert('a short period is refused too', false, 'it was accepted');
  exception when check_violation then
    perform public._assert('a short period is refused too', true);
  end;

  -- The shape the form actually sends still works.
  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, '2026-07-01', '2026-07-31', 1000, 1200, 10);
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'electricity' and period_start = '2026-07-01';
  perform public._assert_num('a whole-month reading is accepted and billed', v_n, 1);
end $$;


\echo ''
\echo '=== the building rate cascades, but only where it should ========='
-- 20260816000100 put the electricity rate on the property so a whole building
-- can be re-priced at once. The risk in that is a blanket UPDATE flattening
-- figures somebody set deliberately — the shape that once re-priced a Rs 25,000
-- one-off down to Rs 2,000 (20260808000700:145-172). These assertions pin the
-- four exclusions and, above all, that history does not move.
do $$
declare
  v_prop    uuid;
  v_follow  uuid;   -- on the building's rate
  v_own     uuid;   -- deliberately held at a different price
  v_nometer uuid;   -- NULL: no sub-meter here
  v_ended   uuid;   -- tenancy already over
  v_read    uuid;
begin
  v_follow := public._mk_lease('C1', 10000, 5);
  select u.property_id into v_prop
    from public.units u
    join public.leases l on l.unit_id = u.id
   where l.id = v_follow;

  v_own     := public._mk_lease('C2', 10000, 5, v_prop);
  v_nometer := public._mk_lease('C3', 10000, 5, v_prop);
  v_ended   := public._mk_lease('C4', 10000, 5, v_prop);

  update public.leases set electricity_rate = 10   where id in (v_follow, v_ended);
  update public.leases set electricity_rate = 13   where id = v_own;
  update public.leases set electricity_rate = null where id = v_nometer;
  update public.leases set status = 'ended'        where id = v_ended;

  -- Setting the building's rate for the first time moves nothing: the old value
  -- was NULL, and no lease on a real rate was ever "following" NULL.
  update public.properties set electricity_rate = 10 where id = v_prop;
  perform public._assert_num('naming the rate does not disturb the leases',
    (select electricity_rate from public.leases where id = v_follow), 10);

  -- A month billed at the old price, before the rise.
  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_follow, '2026-06-01', '2026-06-30', 100, 200, 10)
  returning id into v_read;

  -- The building goes to 11.
  update public.properties set electricity_rate = 11 where id = v_prop;

  perform public._assert_num('a lease following the building moves with it',
    (select electricity_rate from public.leases where id = v_follow), 11);
  perform public._assert_num('a lease on its own price is left alone',
    (select electricity_rate from public.leases where id = v_own), 13);
  perform public._assert('a lease with no meter does not get one',
    (select electricity_rate is null from public.leases where id = v_nometer));
  perform public._assert_num('an ended tenancy keeps the price it ended at',
    (select electricity_rate from public.leases where id = v_ended), 10);

  -- THE INVARIANT. A month already billed keeps the figure it was billed with,
  -- in the reading and in the ledger line the reading raised.
  perform public._assert_num('a reading already taken is not re-priced',
    (select amount from public.electricity_readings where id = v_read), 1000);
  perform public._assert_num('and neither is the due it raised',
    (select amount from public.rent_dues
      where lease_id = v_follow and kind = 'electricity' and period_start = '2026-06-01'), 1000);

  -- The property edit form saves every column on every save, so a trigger
  -- without a column list would re-stamp the building on an address typo.
  update public.leases set electricity_rate = 12 where id = v_follow;
  update public.properties set address = '2 Test Road, Mumbai' where id = v_prop;
  perform public._assert_num('editing the address does not cascade',
    (select electricity_rate from public.leases where id = v_follow), 12);
end $$;

rollback;
