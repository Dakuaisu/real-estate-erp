-- =============================================================================
-- 06_billing_test.sql
-- The monthly collection sheet and the tenant's bill for a month.
--
-- The figure worth testing hardest is which arrears belong to WHICH month, and
-- that is decided by the FIFO walk rather than by subtraction: a payment lands
-- on the oldest unpaid line first, so money paid in one month routinely settles
-- another. Every assertion below is built so a naive "total minus payments"
-- implementation would fail it.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@example.test');
insert into auth.users (id, phone) values
  ('33333333-3333-3333-3333-333333333333', '+919000000001');
insert into public.profiles (id, role, name, email, phone) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin', 'Owner', 'owner@example.test', null),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager', null, '+919000000001');

insert into public.properties (id, name, type, address) values
  ('aaaaaaaa-0000-0000-0000-0000000000b1', 'Market Complex', 'commercial', 'MG Road, Pune'),
  ('aaaaaaaa-0000-0000-0000-0000000000b2', 'Other Building', 'commercial', 'Elsewhere');
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000b1', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Shop 1'),
  ('bbbbbbbb-0000-0000-0000-0000000000b2', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Shop 2'),
  ('bbbbbbbb-0000-0000-0000-0000000000b3', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Shop 3'),
  ('bbbbbbbb-0000-0000-0000-0000000000b9', 'aaaaaaaa-0000-0000-0000-0000000000b2', 'Far Shop');
insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-0000000000b1', 'Anil Sharma', '+919812300601'),
  ('cccccccc-0000-0000-0000-0000000000b2', 'Meera Iyer',  '+919812300602'),
  ('cccccccc-0000-0000-0000-0000000000b9', 'Far Tenant',  '+919812300609');

-- Shop 1: three months of rent + electricity, one payment that covers the first
-- month and part of the second. Shop 2: paid up. Shop 3: vacant.
insert into public.leases (id, unit_id, tenant_id, rent_amount, due_day, status, start_date, electricity_rate) values
  ('dddddddd-0000-0000-0000-0000000000b1', 'bbbbbbbb-0000-0000-0000-0000000000b1',
   'cccccccc-0000-0000-0000-0000000000b1', 20000, 5, 'active', '2026-01-01', 10),
  ('dddddddd-0000-0000-0000-0000000000b2', 'bbbbbbbb-0000-0000-0000-0000000000b2',
   'cccccccc-0000-0000-0000-0000000000b2', 15000, 5, 'active', '2026-01-01', 10),
  ('dddddddd-0000-0000-0000-0000000000b9', 'bbbbbbbb-0000-0000-0000-0000000000b9',
   'cccccccc-0000-0000-0000-0000000000b9', 50000, 5, 'active', '2026-01-01', 10);

do $$
declare m date; i int;
begin
  for i in 0..2 loop
    m := (date '2026-01-01' + (i || ' months')::interval)::date;
    -- Shop 1: rent 20,000 + electricity 1,000 each month = 21,000/month, 63,000 total.
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values ('dddddddd-0000-0000-0000-0000000000b1', m, (m + interval '1 month - 1 day')::date, m + 4, 20000, 'rent');
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values ('dddddddd-0000-0000-0000-0000000000b1', m, (m + interval '1 month - 1 day')::date,
            1000 + i * 100, 1100 + i * 100, 10);
    -- Shop 2: rent only, paid in full.
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values ('dddddddd-0000-0000-0000-0000000000b2', m, (m + interval '1 month - 1 day')::date, m + 4, 15000, 'rent');
    insert into public.payments (lease_id, amount, paid_date, mode)
    values ('dddddddd-0000-0000-0000-0000000000b2', 15000, m + 6, 'UPI');
  end loop;
end $$;

-- A charge on Shop 1 in March only.
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
values ('dddddddd-0000-0000-0000-0000000000b1', '2026-03-01', '2026-03-31', '2026-03-05',
        2500, 'charge', 'Signage');

-- ONE payment of 30,000 against Shop 1. FIFO settles January in full (21,000)
-- and 9,000 of February. Nothing of March. A "total minus payments" sum would
-- spread this differently and get every month below wrong.
insert into public.payments (lease_id, amount, paid_date, mode)
values ('dddddddd-0000-0000-0000-0000000000b1', 30000, '2026-02-10', 'Bank transfer');

insert into public.property_assignments (user_id, property_id) values
  ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-0000000000b1');


\echo ''
\echo '=== the collection sheet ========================================='
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare r record; v_n int;
begin
  select count(*) into v_n from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01');
  perform public._assert_num('every unit is a row, vacant ones included', v_n, 3);

  select * into r from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01') s where s.unit_label = 'Shop 1';

  perform public._assert_text('the tenant is named', r.tenant_name, 'Anil Sharma');
  perform public._assert_text('with their mobile', r.tenant_phone, '+919812300601');
  perform public._assert_num('opening reading', r.opening_reading, 1200);
  perform public._assert_num('closing reading', r.closing_reading, 1300);
  perform public._assert_num('units used in the month', r.units_consumed, 100);
  perform public._assert_num('at the rate on the reading', r.rate_per_unit, 10);
  perform public._assert_num('so electricity is 1,000', r.electricity_amount, 1000);
  perform public._assert_num('rent for the month', r.rent_amount, 20000);
  perform public._assert_num('and the charge raised that month', r.other_charges, 2500);
  perform public._assert_num('the month totals 23,500', r.month_total, 23500);

  -- Jan and Feb raised 21,000 each. The 30,000 paid settles Jan in full and
  -- 9,000 of Feb, leaving 12,000 outstanding before March.
  perform public._assert_num('arrears before this month are the FIFO remainder',
    r.pending_before, 12000);
  -- 63,000 raised over three months + 2,500 charge - 30,000 paid.
  perform public._assert_num('and the total owed now includes this month',
    r.total_due, 35500);

  -- A shop that has paid every month shows nothing owing anywhere.
  select * into r from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01') s where s.unit_label = 'Shop 2';
  perform public._assert_num('a tenant who pays owes nothing before', r.pending_before, 0);
  perform public._assert_num('and nothing now', r.total_due, 0);
  perform public._assert('with no meter reading on file', r.units_consumed is null);

  -- The empty shop.
  select * into r from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01') s where s.unit_label = 'Shop 3';
  perform public._assert('a vacant shop has no tenant', r.tenant_name is null);
  perform public._assert_num('and no money against it', r.total_due, 0);

  -- A month before the tenancy started.
  select count(*) into v_n from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2025-06-01') s where s.month_total > 0;
  perform public._assert_num('a month with no billing is all zeroes', v_n, 0);
end $$;


\echo ''
\echo '=== the sheet obeys RLS like everything else ====================='
do $$
declare v_n int;
begin
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);

  select count(*) into v_n from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01');
  perform public._assert_num('a manager gets their own building', v_n, 3);

  select count(*) into v_n from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b2', '2026-03-01');
  perform public._assert_num('and nothing at all for somebody else''s', v_n, 0);
end $$;


\echo ''
\echo '=== the statement in month mode =================================='
-- Same function as the account statement, given a month. It bills what the month
-- charged, settled or not — a tenant who has paid needs to see the month they
-- paid for — and reports separately what is still owed on it.
do $$
declare v_st jsonb; v_ag jsonb; v_line jsonb;
begin
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2026-03-01');

  perform public._assert_text('addressed to the tenant', v_st->>'tenant_name', 'Anil Sharma');
  perform public._assert_text('and knows which month it is for',
    v_st->>'month', '2026-03-01');

  select a into v_ag from jsonb_array_elements(v_st->'agreements') a
   where a->>'unit_label' = 'Shop 1';
  perform public._assert_text('naming the shop', v_ag->>'unit_label', 'Shop 1');
  perform public._assert_text('and the building', v_ag->>'property_name', 'Market Complex');
  perform public._assert_num('three lines: rent, electricity, the charge',
    jsonb_array_length(v_ag->'lines'), 3);
  perform public._assert_num('charging 23,500 for the month',
    (v_st->>'total_charged')::numeric, 23500);

  -- Nothing has been paid towards March, so all of it is still owed. This is the
  -- assertion that separates FIFO from "payments made in March".
  perform public._assert_num('all of which is still unpaid',
    (v_st->>'total_still_due')::numeric, 23500);

  -- The month's figure is NOT the account balance, and the statement carries
  -- both so the screen never has to guess which it is showing.
  perform public._assert_num('while the account itself stands higher',
    (v_st->>'total_outstanding')::numeric, 35500);

  select l into v_line from jsonb_array_elements(v_ag->'lines') l
   where l->>'kind' = 'electricity';
  perform public._assert_num('the electricity line shows the opening reading',
    (v_line->>'opening_reading')::numeric, 1200);
  perform public._assert_num('the closing reading', (v_line->>'closing_reading')::numeric, 1300);
  perform public._assert_num('the units between them', (v_line->>'units_consumed')::numeric, 100);
  perform public._assert_num('and the rate they were charged at',
    (v_line->>'rate_per_unit')::numeric, 10);

  select l into v_line from jsonb_array_elements(v_ag->'lines') l where l->>'kind' = 'charge';
  perform public._assert_text('the charge is named, not just "charge"',
    v_line->>'label', 'Signage');

  -- February: 21,000 raised, 9,000 of it settled by the January payment.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2026-02-01');
  perform public._assert_num('February charged 21,000',
    (v_st->>'total_charged')::numeric, 21000);
  perform public._assert_num('of which 12,000 is still owed',
    (v_st->>'total_still_due')::numeric, 12000);

  -- January was settled in full by that same payment, and still appears.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2026-01-01');
  perform public._assert_num('January still shows what it charged',
    (v_st->>'total_charged')::numeric, 21000);
  perform public._assert_num('with nothing left owing on it',
    (v_st->>'total_still_due')::numeric, 0);

  -- A month the tenancy never billed.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2025-05-01');
  perform public._assert_num('a month with no lines charges nothing',
    (v_st->>'total_charged')::numeric, 0);
  perform public._assert_num('and lists no agreements',
    jsonb_array_length(v_st->'agreements'), 0);
end $$;

do $$
declare v_st jsonb;
begin
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b9', '2026-03-01');
  perform public._assert('a manager cannot bill another building''s tenant', v_st is null);
end $$;


\echo '=== the whole-account statement =================================='
-- Anil holds Shop 1 (behind) and, from here on, Shop 4 (paid ahead). That is the
-- case the arithmetic has to get right: a credit on one agreement must not net
-- off arrears on another, because the netted figure reads as good news and
-- nobody checks good news.
reset role;
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000b4', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Shop 4');
insert into public.leases (id, unit_id, tenant_id, rent_amount, due_day, status, start_date) values
  ('dddddddd-0000-0000-0000-0000000000b4', 'bbbbbbbb-0000-0000-0000-0000000000b4',
   'cccccccc-0000-0000-0000-0000000000b1', 8000, 5, 'active', '2026-01-01');
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
values ('dddddddd-0000-0000-0000-0000000000b4', '2026-01-01', '2026-01-31', '2026-01-05', 8000, 'rent');
-- 10,000 against an 8,000 month: 2,000 in credit.
insert into public.payments (lease_id, amount, paid_date, mode)
values ('dddddddd-0000-0000-0000-0000000000b4', 10000, '2026-01-06', 'UPI');

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare
  v_st jsonb; v_shop1 jsonb; v_shop4 jsonb; v_line jsonb;
begin
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1');

  perform public._assert_text('addressed to the tenant', v_st->>'tenant_name', 'Anil Sharma');

  -- Only what is pending: the agreement that is paid up is not on a list of
  -- what is owed. Its credit is still counted below, which is the point.
  perform public._assert_num('only the agreement that owes anything is listed',
    jsonb_array_length(v_st->'agreements'), 1);

  select a into v_shop1 from jsonb_array_elements(v_st->'agreements') a
   where a->>'unit_label' = 'Shop 1';
  select a into v_shop4 from jsonb_array_elements(v_st->'agreements') a
   where a->>'unit_label' = 'Shop 4';
  perform public._assert('and the settled one is left off entirely', v_shop4 is null);

  -- Shop 1: 63,000 of rent and electricity plus a 2,500 charge, 30,000 paid.
  perform public._assert_num('the agreement in arrears carries its own total',
    (v_shop1->>'outstanding')::numeric, 35500);
  perform public._assert_num('and no credit', (v_shop1->>'credit')::numeric, 0);

  -- THE assertion. Netting would give 33,500 and read as if the tenant were
  -- 2,000 better off than they are.
  perform public._assert_num('the total is floored per agreement, not netted',
    (v_st->>'total_outstanding')::numeric, 35500);
  perform public._assert_num('with the credit shown, never deducted',
    (v_st->>'total_credit')::numeric, 2000);

  -- Shop 1 raised 7 lines — rent and electricity for three months, plus March's
  -- charge. The 30,000 settled January's two in full and part of February's
  -- rent, so 5 remain.
  perform public._assert_num('settled lines are left off',
    jsonb_array_length(v_shop1->'lines'), 5);

  -- Oldest first, so the conversation starts where the debt does.
  select (v_shop1->'lines')->0 into v_line;
  perform public._assert_text('the oldest unpaid line comes first',
    v_line->>'period_start', '2026-02-01');
  perform public._assert_num('and shows what was already covered against it',
    (v_line->>'covered')::numeric, 9000);
  perform public._assert_num('as well as what is left on it',
    (v_line->>'outstanding')::numeric, 11000);

  perform public._assert_text('and the account names its oldest debt',
    v_st->>'oldest_unpaid_due_date', '2026-02-05');

  -- A tenant who owes nothing still gets a statement, just an empty one.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b2');
  perform public._assert_num('with no agreements on it',
    jsonb_array_length(v_st->'agreements'), 0);
  perform public._assert_num('a settled tenant owes nothing',
    (v_st->>'total_outstanding')::numeric, 0);
  perform public._assert('and has no oldest debt',
    v_st->'oldest_unpaid_due_date' = 'null'::jsonb);
end $$;

do $$
declare v_st jsonb;
begin
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);

  -- The manager sees the agreements on their own building and no others, so the
  -- statement they can print is scoped by the same policies as everything else.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1');
  perform public._assert_num('a manager gets the agreements they manage',
    jsonb_array_length(v_st->'agreements'), 1);

  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b9');
  perform public._assert('and nothing for a tenant of another building',
    v_st is null);
end $$;

reset role;

\echo ''
\echo '=== billing suite passed ========================================='

rollback;
