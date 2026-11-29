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

-- Shop 1: three months of electricity plus one charge, and a payment that covers
-- the first month and part of the second. Shop 2: nothing billable, rent ticked
-- off. Shop 3: vacant.
--
-- RENT IS A REMINDER HERE, NEVER A FIGURE. 20260822000800 took the amount out of
-- the schema, so every rupee below is electricity or a charge and the totals are
-- correspondingly smaller than the ones this suite used to assert.
insert into public.leases (id, unit_id, tenant_id, due_day, status, start_date, electricity_rate) values
  ('dddddddd-0000-0000-0000-0000000000b1', 'bbbbbbbb-0000-0000-0000-0000000000b1',
   'cccccccc-0000-0000-0000-0000000000b1', 5, 'active', '2026-01-01', 10),
  ('dddddddd-0000-0000-0000-0000000000b2', 'bbbbbbbb-0000-0000-0000-0000000000b2',
   'cccccccc-0000-0000-0000-0000000000b2', 5, 'active', '2026-01-01', 10),
  ('dddddddd-0000-0000-0000-0000000000b9', 'bbbbbbbb-0000-0000-0000-0000000000b9',
   'cccccccc-0000-0000-0000-0000000000b9', 5, 'active', '2026-01-01', 10);

do $$
declare m date; i int;
begin
  for i in 0..2 loop
    m := (date '2026-01-01' + (i || ' months')::interval)::date;
    -- Shop 1: 100 units at 10 = 1,000 a month. The rent_dues row behind each
    -- reading is written by sync_electricity_due(), never by hand.
    insert into public.electricity_readings
      (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
    values ('dddddddd-0000-0000-0000-0000000000b1', m, (m + interval '1 month - 1 day')::date,
            1000 + i * 100, 1100 + i * 100, 10);

    -- The rent months themselves, raised for both shops and ticked only for
    -- Shop 2. No amount is involved: a reminder records that the month is owed.
    insert into public.rent_periods (lease_id, period_start, period_end, due_date)
    values ('dddddddd-0000-0000-0000-0000000000b1', m, (m + interval '1 month - 1 day')::date, m + 4);
    insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
    values ('dddddddd-0000-0000-0000-0000000000b2', m, (m + interval '1 month - 1 day')::date, m + 4,
            (m + 6)::timestamptz);
  end loop;
end $$;

-- A charge on Shop 1 in March only.
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
values ('dddddddd-0000-0000-0000-0000000000b1', '2026-03-01', '2026-03-31', '2026-03-05',
        2500, 'charge', 'Signage');

-- ONE payment of 1,400 against Shop 1, which was raised 1,000 in January, 1,000
-- in February and 3,500 in March (1,000 of electricity plus the 2,500 charge):
-- 5,500 in all. FIFO settles January in full and 400 of February. Nothing of
-- March. A "total minus payments" sum would spread this differently and get
-- every month below wrong.
insert into public.payments (lease_id, amount, paid_date, mode)
values ('dddddddd-0000-0000-0000-0000000000b1', 1400, '2026-02-10', 'Bank transfer');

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
  -- A tick, not a figure. March's reminder was raised and nobody has settled it.
  perform public._assert('rent for the month is still outstanding',
    r.rent_received = false);
  perform public._assert_num('and the charge raised that month', r.other_charges, 2500);
  perform public._assert_num('the month totals 3,500', r.month_total, 3500);

  -- Jan and Feb raised 1,000 each. The 1,400 paid settles Jan in full and 400 of
  -- Feb, leaving 600 outstanding before March.
  perform public._assert_num('arrears before this month are the FIFO remainder',
    r.pending_before, 600);
  -- 3,000 of electricity over three months + 2,500 charge - 1,400 paid.
  perform public._assert_num('and the total owed now includes this month',
    r.total_due, 4100);

  -- A shop that has paid every month shows nothing owing anywhere.
  select * into r from public.get_property_month_sheet(
    'aaaaaaaa-0000-0000-0000-0000000000b1', '2026-03-01') s where s.unit_label = 'Shop 2';
  perform public._assert_num('a tenant who pays owes nothing before', r.pending_before, 0);
  perform public._assert_num('and nothing now', r.total_due, 0);
  perform public._assert('with no meter reading on file', r.units_consumed is null);
  -- The one thing the sheet still says about their rent: it has been had.
  perform public._assert('and their rent for the month is ticked off',
    r.rent_received = true);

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
  -- Two lines, not three: rent is a reminder and carries no money, so it has
  -- nothing to bill on a statement.
  perform public._assert_num('two lines: electricity and the charge',
    jsonb_array_length(v_ag->'lines'), 2);
  perform public._assert_num('charging 3,500 for the month',
    (v_st->>'total_charged')::numeric, 3500);

  -- Nothing has been paid towards March, so all of it is still owed. This is the
  -- assertion that separates FIFO from "payments made in March".
  perform public._assert_num('all of which is still unpaid',
    (v_st->>'total_still_due')::numeric, 3500);

  -- The month's figure is NOT the account balance, and the statement carries
  -- both so the screen never has to guess which it is showing.
  perform public._assert_num('while the account itself stands higher',
    (v_st->>'total_outstanding')::numeric, 4100);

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

  -- February: 1,000 raised, 400 of it settled by what was left of the payment.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2026-02-01');
  perform public._assert_num('February charged 1,000',
    (v_st->>'total_charged')::numeric, 1000);
  perform public._assert_num('of which 600 is still owed',
    (v_st->>'total_still_due')::numeric, 600);

  -- January was settled in full by that same payment, and still appears.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b1', '2026-01-01');
  perform public._assert_num('January still shows what it charged',
    (v_st->>'total_charged')::numeric, 1000);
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

  /*
   * Changed by 20260810000100. The statement used to come back NULL, because the
   * tenant CTE was emptied by tenants_select. The tenant row is portfolio-wide
   * now, so the sheet is produced — and what has to be asserted moves from "you
   * get nothing" to "you get nothing of theirs, and you are told so".
   *
   * That last clause is the important one. An empty sheet with no hidden count
   * is what the screen prints as "Nothing is outstanding — this tenant has paid
   * everything raised against them", which for a tenant in arrears on somebody
   * else's building is a false statement about money. hidden_lease_count is what
   * makes the screen say "no agreements you can see" instead.
   */
  perform public._assert('the statement is produced, since the tenant is visible',
    v_st is not null);
  perform public._assert_num('but carries none of the other manager''s agreements',
    jsonb_array_length(v_st->'agreements'), 0);
  perform public._assert_num('and reports nothing owing',
    (v_st->>'total_still_due')::numeric, 0);
  perform public._assert('while declaring the agreements it cannot show',
    (v_st->>'hidden_lease_count')::int > 0);
end $$;


\echo '=== the whole-account statement =================================='
-- Anil holds Shop 1 (behind) and, from here on, Shop 4 (paid ahead). That is the
-- case the arithmetic has to get right: a credit on one agreement must not net
-- off arrears on another, because the netted figure reads as good news and
-- nobody checks good news.
reset role;
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000b4', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Shop 4');
insert into public.leases (id, unit_id, tenant_id, due_day, status, start_date) values
  ('dddddddd-0000-0000-0000-0000000000b4', 'bbbbbbbb-0000-0000-0000-0000000000b4',
   'cccccccc-0000-0000-0000-0000000000b1', 5, 'active', '2026-01-01');
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
values ('dddddddd-0000-0000-0000-0000000000b4', '2026-01-01', '2026-01-31', '2026-01-05',
        2000, 'charge', 'Fit-out');
-- 4,000 against a 2,000 month: 2,000 in credit.
insert into public.payments (lease_id, amount, paid_date, mode)
values ('dddddddd-0000-0000-0000-0000000000b4', 4000, '2026-01-06', 'UPI');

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

  -- Shop 1: 3,000 of electricity plus a 2,500 charge, 1,400 paid.
  perform public._assert_num('the agreement in arrears carries its own total',
    (v_shop1->>'outstanding')::numeric, 4100);
  perform public._assert_num('and no credit', (v_shop1->>'credit')::numeric, 0);

  -- THE assertion. Netting would give 2,100 and read as if the tenant were
  -- 2,000 better off than they are.
  perform public._assert_num('the total is floored per agreement, not netted',
    (v_st->>'total_outstanding')::numeric, 4100);
  perform public._assert_num('with the credit shown, never deducted',
    (v_st->>'total_credit')::numeric, 2000);

  -- Shop 1 raised 4 lines — electricity for three months, plus March's charge.
  -- The 1,400 settled January's in full and part of February's, so 3 remain.
  perform public._assert_num('settled lines are left off',
    jsonb_array_length(v_shop1->'lines'), 3);

  -- Oldest first, so the conversation starts where the debt does.
  select (v_shop1->'lines')->0 into v_line;
  perform public._assert_text('the oldest unpaid line comes first',
    v_line->>'period_start', '2026-02-01');
  perform public._assert_num('and shows what was already covered against it',
    (v_line->>'covered')::numeric, 400);
  perform public._assert_num('as well as what is left on it',
    (v_line->>'outstanding')::numeric, 600);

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

  -- Account mode, same change as the month-mode assertion above: the sheet is
  -- produced because the tenant is visible, and is empty of the other manager's
  -- agreements while saying how many it is holding back.
  v_st := public.get_tenant_statement('cccccccc-0000-0000-0000-0000000000b9');
  perform public._assert('a tenant of another building still yields a statement',
    v_st is not null);
  perform public._assert_num('carrying none of their agreements',
    jsonb_array_length(v_st->'agreements'), 0);
  perform public._assert('and naming the count it cannot show',
    (v_st->>'hidden_lease_count')::int > 0);
end $$;

reset role;

\echo '=== rent without a money balance ================================'
do $$
declare
  m date := date_trunc('month', current_date)::date;
  v_lease constant uuid := 'dddddddd-0000-0000-0000-0000000000b2';
begin
  -- Isolate from the fixed-date collection sheet fixtures above.
  delete from public.rent_periods where lease_id = v_lease;
  insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
  select v_lease, r.month, (r.month + interval '1 month - 1 day')::date, r.month + 4,
         case when r.offset_month = -3 then now() end
  from generate_series(-3, 1) g(n)
  cross join lateral (select (m + g.n * interval '1 month')::date, g.n) r(month, offset_month)
  where r.offset_month <> 0;
  insert into public.rent_periods (lease_id, period_start, period_end, due_date)
  values ('dddddddd-0000-0000-0000-0000000000b9', (m - interval '1 month')::date, m - 1, (m - interval '1 month')::date + 4);
end $$;

set local role authenticated;
do $$
declare
  m date := date_trunc('month', current_date)::date;
  v_tenant constant uuid := 'cccccccc-0000-0000-0000-0000000000b2';
  v_other constant uuid := 'cccccccc-0000-0000-0000-0000000000b9';
  v_statement jsonb;
  v_rent jsonb;
  r record;
begin
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_statement := public.get_tenant_statement(v_tenant);
  v_rent := v_statement #> '{agreements,0,rent_months}';
  perform public._assert_num('a rent-only account has an agreement on the statement',
    jsonb_array_length(v_statement->'agreements'), 1);
  perform public._assert_num('account names due unticked months only', jsonb_array_length(v_rent), 2);
  perform public._assert_text('the older unpaid month comes first',
    v_rent #>> '{0,period_start}', (m - interval '2 months')::date::text);
  perform public._assert_text('the second due month is also listed',
    v_rent #>> '{1,period_start}', (m - interval '1 month')::date::text);
  perform public._assert('rent is not priced and does not create a ledger line',
    not (v_rent->0 ? 'amount') and v_statement #> '{agreements,0,lines}' = '[]'::jsonb);
  perform public._assert_num('money balance remains zero', (v_statement->>'total_outstanding')::numeric, 0);

  v_statement := public.get_tenant_statement(v_tenant, (m - interval '1 month')::date + 10);
  v_rent := v_statement #> '{agreements,0,rent_months}';
  perform public._assert_num('month mode names the selected unticked month only', jsonb_array_length(v_rent), 1);
  perform public._assert('it reports rent not received', v_rent #> '{0,received}' = 'false'::jsonb);
  v_statement := public.get_tenant_statement(v_tenant, (m - interval '3 months')::date);
  perform public._assert('the ticked rent-only month is shown as received',
    v_statement #> '{agreements,0,rent_months,0,received}' = 'true'::jsonb);

  select * into r from public.get_tenant_directory() where tenant_id = v_tenant;
  perform public._assert_num('tenant directory sees two due months', r.unpaid_rent_count, 2);
  perform public._assert_num('tenant directory still owes zero for bills', r.total_outstanding, 0);
  select * into r from public.get_unit_directory('aaaaaaaa-0000-0000-0000-0000000000b1') where tenant_id = v_tenant;
  perform public._assert_num('the current lease shows both rent months on the unit list', r.unpaid_rent_count, 2);
  perform public._assert_num('the unit still owes zero for bills', r.total_outstanding, 0);

  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
  perform public._assert_num('manager sees own tenant’s due months',
    (select unpaid_rent_count from public.get_tenant_directory() where tenant_id = v_tenant), 2);
  perform public._assert_num('directory does not count rent outside the assigned property',
    (select unpaid_rent_count from public.get_tenant_directory() where tenant_id = v_other), 0);
  perform public._assert_num('statement does not show an out-of-scope rent reminder',
    jsonb_array_length(public.get_tenant_statement(v_other)->'agreements'), 0);
end $$;
reset role;

\echo ''
\echo '=== billing suite passed ========================================='

rollback;
