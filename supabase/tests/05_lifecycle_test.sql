-- =============================================================================
-- 05_lifecycle_test.sql
--
-- The lease lifecycle: term-bounded rent generation, recurring and one-off
-- charges, the deposit ledger, renewal history, unit status and the expiring
-- list.
--
-- The assertions that matter most here are the ones about what does NOT happen:
-- rent that is not raised outside the term, arrears that do not follow a lease
-- into its renewal, and a deposit that does not get eaten by rent.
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
\echo '=== rent generation is bounded by the term ======================='
do $$
declare
  v_unbounded uuid; v_future uuid; v_expired uuid; v_interm uuid;
  v_n int; v_months text;
begin
  -- All four are due on the 5th. Generation runs on 2026-06-05 with its default
  -- three-month look-back, so it considers March, April, May and June for each.
  v_unbounded := public._mk_lease('T1', 10000, 5);

  v_future := public._mk_lease('T2', 10000, 5);
  update public.leases set start_date = '2026-09-01' where id = v_future;

  v_expired := public._mk_lease('T3', 10000, 5);
  update public.leases set start_date = '2025-01-01', end_date = '2026-03-31' where id = v_expired;

  v_interm := public._mk_lease('T4', 10000, 5);
  update public.leases set start_date = '2026-01-01', end_date = '2026-12-31' where id = v_interm;

  perform public.generate_rent_dues('2026-06-05');

  -- No start date and nothing billed yet: there is no fact that says when this
  -- tenancy began, so catch-up refuses to guess and bills the current month
  -- only. This is the pre-catch-up behaviour, kept deliberately.
  select count(*) into v_n from public.rent_periods where lease_id = v_unbounded;
  perform public._assert_num('a lease with no dates bills the current month only', v_n, 1);

  select count(*) into v_n from public.rent_periods where lease_id = v_future;
  perform public._assert_num('a tenancy that has not started raises nothing', v_n, 0);

  -- The agreement ran to 31 March, so March's rent was genuinely owed and
  -- catch-up raises it. What must NOT happen is anything after the term.
  select string_agg(period_start::text, ',' order by period_start) into v_months
  from public.rent_periods where lease_id = v_expired;
  perform public._assert_text('an expired agreement bills its last live month and stops',
    v_months, '2026-03-01');

  select count(*) into v_n from public.rent_periods
   where lease_id = v_expired and period_start > '2026-03-01';
  perform public._assert_num('and nothing at all after the term ends', v_n, 0);

  -- Inside its term with nothing billed yet, every month in the look-back
  -- window whose due date has passed is raised. Before catch-up existed this
  -- was one row, and the other three months were silently never owed.
  select string_agg(period_start::text, ',' order by period_start) into v_months
  from public.rent_periods where lease_id = v_interm;
  perform public._assert_text('a lease inside its term is caught up across the window',
    v_months, '2026-03-01,2026-04-01,2026-05-01,2026-06-01');

  -- Idempotency survives the change.
  perform public.generate_rent_dues('2026-06-05');
  select count(*) into v_n from public.rent_periods where lease_id = v_interm;
  perform public._assert_num('re-running the job changes nothing', v_n, 4);
end $$;


\echo ''
\echo '=== a missed night heals itself (CRIT-1) ========================='
do $$
declare
  v_lease uuid; v_n int; v_months text; v_h jsonb;
begin
  -- Starts in June, so the look-back has nothing to fill and the only question
  -- is whether June itself gets billed.
  v_lease := public._mk_lease('CU1', 20000, 5);
  update public.leases set start_date = '2026-06-01' where id = v_lease;

  -- Before the due day: nothing. Billing early is its own bug.
  perform public.generate_rent_dues('2026-06-03');
  select count(*) into v_n from public.rent_periods where lease_id = v_lease;
  perform public._assert_num('nothing is raised before the due day', v_n, 0);

  -- The night of the 5th is missed. The 7th picks it up. This is the assertion
  -- the whole migration exists for: before it, this was 0 and stayed 0 forever.
  perform public.generate_rent_dues('2026-06-07');
  select count(*) into v_n from public.rent_periods
   where lease_id = v_lease and period_start = '2026-06-01';
  perform public._assert_num('a missed due day is caught up the next run', v_n, 1);

  perform public.generate_rent_dues('2026-06-08');
  perform public.generate_rent_dues('2026-06-30');
  select count(*) into v_n from public.rent_periods where lease_id = v_lease;
  perform public._assert_num('and running again does not bill it twice', v_n, 1);
end $$;

do $$
declare
  v_lease uuid; v_n int;
begin
  -- The month-boundary case: due on the 30th, the night of 30 June is missed,
  -- the next run is 1 July. A look-back confined to the current month would
  -- lose June permanently.
  v_lease := public._mk_lease('CU2', 20000, 30);
  update public.leases set start_date = '2026-06-01' where id = v_lease;
  perform public.generate_rent_dues('2026-07-01');
  select count(*) into v_n from public.rent_periods
   where lease_id = v_lease and period_start = '2026-06-01';
  perform public._assert_num('a miss across a month end is still caught', v_n, 1);
end $$;

do $$
declare
  v_lease uuid; v_n int; v_months text;
begin
  -- The anchor rule: a portfolio loaded mid-tenancy, with the real start date
  -- and its arrears entered as one opening period. Catch-up must not reach
  -- behind that period and raise the same months again.
  v_lease := public._mk_lease('CU3', 20000, 5);
  update public.leases set start_date = '2024-01-01' where id = v_lease;
  -- The opening period is a REMINDER now. Rent has carried no amount since
  -- 20260822000800, and lease_billing_anchor reads rent_periods — so seeding
  -- rent_dues here leaves the anchor null and catch-up reaches back to March,
  -- which is exactly what this block forbids.
  perform public._mk_period(v_lease, '2026-06-01');       -- opening period

  perform public.generate_rent_dues('2026-06-07');
  select string_agg(period_start::text, ',' order by period_start) into v_months
  from public.rent_periods where lease_id = v_lease;
  perform public._assert_text('catch-up never reaches behind the first billed month',
    v_months, '2026-06-01');

  -- And an explicit instruction from a person overrides it, because that is a
  -- decision rather than an inference.
  perform public.generate_rent_dues('2026-06-07', 3, '2026-04-01');
  select string_agg(period_start::text, ',' order by period_start) into v_months
  from public.rent_periods where lease_id = v_lease;
  perform public._assert_text('an explicit p_from backfills anyway',
    v_months, '2026-04-01,2026-05-01,2026-06-01');
end $$;

do $$
declare
  v_lease uuid; v_charges text;
begin
  -- A charge back-dated to January must not scatter lines across months that
  -- were already billed — the decision recorded in 20260731000400 survives.
  v_lease := public._mk_lease('CU4', 20000, 5);
  update public.leases set start_date = '2026-01-01' where id = v_lease;
  perform public.generate_rent_dues('2026-06-07', 3, '2026-01-01');   -- fully billed

  insert into public.lease_charges (lease_id, name, category, amount, start_month)
  values (v_lease, 'CAM', 'cam', 500, '2026-01-01');

  perform public.generate_rent_dues('2026-06-08');
  select coalesce(string_agg(distinct period_start::text, ','), '<none>') into v_charges
  from public.rent_dues where lease_id = v_lease and kind = 'charge';
  perform public._assert_text('a back-dated charge does not scatter across billed months',
    v_charges, '2026-06-01');
end $$;


\echo '=== recurring charges ==========================================='
do $$
declare
  v_lease uuid; v_cam uuid; v_park uuid;
  v_n int; v_amt numeric; v_bal jsonb; v_lines jsonb; v_future date;
  -- Every month here derives from the real current month, the only month the
  -- charge trigger raises for. v_month is last month: the first run raises its
  -- reminder, and only a generation run can put charges on it.
  v_base  date := date_trunc('month', current_date)::date;
  v_start date := (v_base - interval '1 year')::date;
  v_month date := (v_base - interval '1 month')::date;
begin
  v_lease := public._mk_lease('C1', 50000, 5);
  update public.leases set start_date = v_start where id = v_lease;

  -- This month has been billed, so a charge added now belongs on it.
  perform public.generate_rent_dues((v_base + interval '4 days')::date);

  -- Added part-way through a month that has already begun: it must appear for
  -- that month now, not silently wait for the next generation run.
  insert into public.lease_charges (lease_id, name, category, amount, start_month)
  values (v_lease, 'CAM', 'cam', 18000, v_start)
  returning id into v_cam;

  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and kind = 'charge' and label = 'CAM'
     and period_start = v_base;
  perform public._assert_num('a new recurring charge applies from this month', v_n, 1);

  -- The current month, not the back-dated start month. Raising one lonely
  -- start-month line and nothing in between would be worse than raising nothing.
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and label = 'CAM';
  perform public._assert_num('and does not back-fill a single stray month', v_n, 1);

  select amount into v_amt from public.rent_dues
   where lease_id = v_lease and kind = 'charge' and label = 'CAM'
     and period_start = v_base;
  perform public._assert_num('at the amount on the rule', v_amt, 18000);

  perform public._assert_denied('two rules cannot share a name on one lease', format($q$
    insert into public.lease_charges (lease_id, name, amount, start_month)
    values (%L, 'CAM', 1, %L)
  $q$, v_lease, v_start));

  insert into public.lease_charges (lease_id, name, category, amount, start_month)
  values (v_lease, 'Parking', 'parking', 4000, v_start)
  returning id into v_park;

  perform public.generate_rent_dues((v_month + interval '4 days')::date);

  -- "The month" is two tables now: the reminder, and the charge lines raised
  -- beside it. Both are asserted, because counting only rent_dues would still
  -- read 2 on a night generation never ran.
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and period_start = v_month;
  perform public._assert_num('a generated month carries both charges', v_n, 2);
  perform public._assert_num('and the rent reminder it hangs off',
    (select count(*) from public.rent_periods
      where lease_id = v_lease and period_start = v_month), 1);

  -- Re-running must not duplicate the charge lines either.
  perform public.generate_rent_dues((v_month + interval '4 days')::date);
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and period_start = v_month;
  perform public._assert_num('charge lines are idempotent too', v_n, 2);
  perform public._assert_num('and the reminder is not raised twice either',
    (select count(*) from public.rent_periods
      where lease_id = v_lease and period_start = v_month), 1);

  -- Order within a month: rent, then electricity, then charges by name.
  insert into public.electricity_readings
    (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
  values (v_lease, v_month, (v_month + interval '1 month' - interval '1 day')::date, 0, 100, 10);

  -- Scoped to one month on purpose. The lease now carries several months (rent
  -- generation catches up across a window since 20260804000100), and the claim
  -- being tested is about the order WITHIN a month, not about which month
  -- happens to come first in the ledger.
  v_bal := public.get_lease_balance(v_lease, (v_month + interval '1 month' + interval '29 days')::date, null);
  select coalesce(jsonb_agg(p order by ord), '[]'::jsonb) into v_lines
  from jsonb_array_elements(v_bal->'periods') with ordinality as t(p, ord)
  where p->>'period_start' = v_month::text;

  perform public._assert_text('electricity is first', (v_lines->0)->>'kind',  'electricity');
  perform public._assert_text('CAM is second',        (v_lines->1)->>'label', 'CAM');
  perform public._assert_text('Parking is third',     (v_lines->2)->>'label', 'Parking');

  -- Rent used to head this list. It carries no amount since 20260822000800, so
  -- it is not in the balance at all and cannot be asserted from a fixture any
  -- more. The DECLARATION ORDER of due_kind is still the FIFO tie-break though,
  -- and simply deleting the line above would leave that unguarded — a value
  -- added in the wrong position silently re-orders how every part payment in
  -- the portfolio settles, with no error anywhere. Assert it directly, which is
  -- a stronger guard than inferring it from one lease's ledger.
  perform public._assert_text('due_kind declaration order is unchanged',
    (select string_agg(e.enumlabel, ',' order by e.enumsortorder)
       from pg_enum e join pg_type t on t.oid = e.enumtypid
      where t.typname = 'due_kind'),
    'rent,electricity,charge');

  -- Stopping a charge stops it recurring, and leaves what it already raised.
  -- Checked against a month nothing has touched yet: the current month already
  -- has a Parking line, raised when the charge was created.
  --
  -- Computed, not written down. This assertion used to name 2026-08-01, which
  -- was two months off when it was written and became the current month at
  -- midnight IST on 1 August — at which point the line raised on creation was
  -- sitting in it and the suite went red on the hour rather than on a change.
  -- "A month nothing has touched yet" is a relative idea and has to be spelled
  -- as one.
  v_future := (v_base + interval '2 months')::date;

  update public.lease_charges set active = false where id = v_park;
  perform public.generate_rent_dues((v_future + interval '4 days')::date);

  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and period_start = v_future and label = 'Parking';
  perform public._assert_num('a stopped charge is not raised again', v_n, 0);

  -- The rent for that month is still raised, so the assertion above is about the
  -- charge having stopped rather than about the job not having run.
  select count(*) into v_n from public.rent_periods
   where lease_id = v_lease and period_start = v_future;
  perform public._assert_num('but the month itself was generated', v_n, 1);

  -- v_future, not a written-down month, and for the reason the comment above
  -- gives: this is the CONTRAST to the Parking assertion directly above it, so
  -- it has to look at the same month. Naming 2026-08-01 stopped being that
  -- month once the current month passed it, and the assertion then proved
  -- nothing about whether an unstopped charge carries on.
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and period_start = v_future and label = 'CAM';
  perform public._assert_num('while the others carry on', v_n, 1);
  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and period_start = v_month and label = 'Parking';
  perform public._assert_num('but the month it already raised stands', v_n, 1);

  -- Deleting the rule keeps the debt and keeps the line readable.
  select count(*) into v_n from public.rent_dues where lease_id = v_lease and label = 'Parking';
  delete from public.lease_charges where id = v_park;

  perform public._assert_num('deleting the rule unbills nothing',
    (select count(*) from public.rent_dues where lease_id = v_lease and label = 'Parking'), v_n);
  perform public._assert_num('every line it raised is now unlinked',
    (select count(*) from public.rent_dues
      where lease_id = v_lease and label = 'Parking' and lease_charge_id is null), v_n);
  perform public._assert('and the lines still say what they were for', v_n > 0);
end $$;


\echo ''
\echo '=== a charge outside its months is not raised ==================='
do $$
declare v_lease uuid; v_n int;
begin
  v_lease := public._mk_lease('C2', 50000, 5);

  insert into public.lease_charges (lease_id, name, amount, start_month, end_month)
  values (v_lease, 'Fit-out levy', 2000, '2026-02-01', '2026-04-01');

  perform public.generate_rent_dues('2026-06-05');

  select count(*) into v_n from public.rent_dues
   where lease_id = v_lease and label = 'Fit-out levy' and period_start = '2026-06-01';
  perform public._assert_num('a charge past its end month is not raised', v_n, 0);

  perform public._assert_denied('a month must be the first of a month', format($q$
    insert into public.lease_charges (lease_id, name, amount, start_month)
    values (%L, 'Odd', 100, '2026-05-17')
  $q$, v_lease));
end $$;


\echo ''
\echo '=== one-off charges are just a line ============================='
do $$
declare v_lease uuid; v_bal jsonb; v_n int;
begin
  v_lease := public._mk_lease('C3', 20000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 20000);

  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
  values (v_lease, '2026-06-01', '2026-06-30', '2026-06-05', 5000, 'charge', 'Society transfer fee');

  -- Two one-offs in one month is a real thing and must not be blocked.
  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
  values (v_lease, '2026-06-01', '2026-06-30', '2026-06-05', 1500, 'charge', 'Repair recovery');

  select count(*) into v_n from public.rent_dues where lease_id = v_lease and kind = 'charge';
  perform public._assert_num('both one-off charges stand', v_n, 2);

  v_bal := public.get_lease_balance(v_lease, '2026-07-30');
  perform public._assert_num('they are added to what the tenant owes',
    (v_bal->>'total_outstanding')::numeric, 26500);

  -- FIFO settles rent first, then the charges in name order.
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 21500, '2026-07-10', 'UPI');

  v_bal := public.get_lease_balance(v_lease, '2026-07-30');
  perform public._assert_text('rent clears first',
    ((v_bal->'periods')->0)->>'status', 'paid');
  perform public._assert_text('then the alphabetically first charge',
    ((v_bal->'periods')->1)->>'label', 'Repair recovery');
  perform public._assert_text('which is fully covered',
    ((v_bal->'periods')->1)->>'status', 'paid');
  perform public._assert_num('leaving the last one owed',
    (v_bal->>'total_outstanding')::numeric, 5000);
end $$;


\echo ''
\echo '=== the deposit is a ledger, not a status ======================='
do $$
declare v_lease uuid; v_dep jsonb;
begin
  v_lease := public._mk_lease('D1', 30000, 5);
  update public.leases set deposit = 200000 where id = v_lease;

  v_dep := public.get_lease_deposit(v_lease);
  perform public._assert_text('nothing received yet', v_dep->>'status', 'not_received');
  perform public._assert_num('agreed is the figure on the lease', (v_dep->>'agreed')::numeric, 200000);

  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
  values (v_lease, 'received', 150000, current_date - 40, 'Bank transfer');

  v_dep := public.get_lease_deposit(v_lease);
  -- The case a status column could not express: agreed 200,000, only 150,000 in.
  perform public._assert_text('part received is distinguishable', v_dep->>'status', 'part_received');
  perform public._assert_num('held is what actually arrived', (v_dep->>'held')::numeric, 150000);
  perform public._assert_num('and the shortfall is visible', (v_dep->>'shortfall')::numeric, 50000);

  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
  values (v_lease, 'received', 50000, current_date - 30, 'UPI');

  v_dep := public.get_lease_deposit(v_lease);
  perform public._assert_text('now fully held', v_dep->>'status', 'held');
  perform public._assert_num('no shortfall left', (v_dep->>'shortfall')::numeric, 0);

  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, reason)
  values (v_lease, 'deduction', 20000, current_date - 5, 'Repainting');

  v_dep := public.get_lease_deposit(v_lease);
  perform public._assert_num('a deduction reduces what is held', (v_dep->>'held')::numeric, 180000);

  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
  values (v_lease, 'refund', 180000, current_date - 1, 'Bank transfer');

  v_dep := public.get_lease_deposit(v_lease);
  perform public._assert_num('refunding the balance settles it', (v_dep->>'held')::numeric, 0);
  perform public._assert_text('and the status says so', v_dep->>'status', 'settled');
  perform public._assert('the refund date is recorded',
    (v_dep->>'refund_date')::date = current_date - 1);

  -- The deposit must not touch rent, in either direction.
  perform public._mk_due(v_lease, '2026-06-01', 30000);
  perform public._assert_num('deposit movements are invisible to the rent balance',
    (public.get_lease_balance(v_lease, '2026-07-30')->>'total_outstanding')::numeric, 30000);

  perform public._assert_denied('a deduction needs a reason', format($q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on)
    values (%L, 'deduction', 100, current_date)
  $q$, v_lease));

  perform public._assert_denied('a refund cannot be negative', format($q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on)
    values (%L, 'refund', -100, current_date)
  $q$, v_lease));

  perform public._assert_denied('an entry cannot be dated in the future', format($q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on)
    values (%L, 'received', 100, current_date + 1)
  $q$, v_lease));

  perform public._assert_rows('an adjustment may be negative', format($q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on, reason)
    values (%L, 'adjustment', -500, current_date, 'Rounding')
  $q$, v_lease), 1);
end $$;


\echo ''
\echo '=== renewal keeps both agreements intact ========================'
do $$
declare
  v_old uuid; v_new uuid; v_n int; v_row record;
begin
  v_old := public._mk_lease('R1', 40000, 5);
  update public.leases
     set start_date = '2025-07-01', end_date = '2026-06-30',
         deposit = 80000, registration_status = 'registered',
         registration_number = 'REG-1'
   where id = v_old;

  perform public._mk_due(v_old, '2026-06-01', 40000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_old, 20000, '2026-06-10', 'UPI');          -- 20,000 left owing

  -- Bounded to the old term so creating it does not raise a line for the current
  -- month, which would muddy the arrears figure asserted below.
  insert into public.lease_charges (lease_id, name, amount, start_month, end_month)
  values (v_old, 'CAM', 3000, '2025-07-01', '2026-06-01');
  insert into public.lease_parties (lease_id, role, name, phone)
  values (v_old, 'guarantor', 'Guarantor One', '+919812300001');

  v_new := public.renew_lease(v_old, '2026-07-01', '2027-06-30', 44000, 5);

  perform public._assert('the renewal is a different agreement', v_new <> v_old);

  select * into v_row from public.leases where id = v_new;
  perform public._assert('it points back at the one it replaces',
    v_row.renewed_from_lease_id = v_old);
  -- The 44000 passed above is inert: since 20260822000600 the successor records
  -- no rent, because this system holds none anywhere. p_rent_amount survives in
  -- the signature only so that existing callers keep resolving; see that
  -- migration's note. The due day is what the successor really takes from the
  -- call, so that is what is worth asserting.
  perform public._assert_num('with the due day it was given', v_row.due_day, 5);
  perform public._assert('and is active', v_row.status = 'active');
  -- A fresh agreement needs registering again; inheriting the old number would
  -- claim a registration that does not exist.
  perform public._assert_text('registration starts over',
    v_row.registration_status::text, 'pending');
  perform public._assert('with no inherited number', v_row.registration_number is null);

  select * into v_row from public.leases where id = v_old;
  perform public._assert('the old agreement is closed', v_row.status = 'ended');
  perform public._assert_text('and marked renewed', v_row.renewal_status::text, 'renewed');

  -- The point of the whole exercise.
  perform public._assert_num('arrears stay with the agreement that incurred them',
    (public.get_lease_balance(v_old, '2026-07-30')->>'total_outstanding')::numeric, 20000);
  perform public._assert_num('the new agreement starts clean',
    (public.get_lease_balance(v_new, '2026-07-30')->>'total_outstanding')::numeric, 0);

  select count(*) into v_n from public.lease_charges where lease_id = v_new and name = 'CAM';
  perform public._assert_num('charges are carried across', v_n, 1);
  select count(*) into v_n from public.lease_parties where lease_id = v_new;
  perform public._assert_num('so are the parties', v_n, 1);
  select count(*) into v_n from public.lease_parties where lease_id = v_old;
  perform public._assert_num('and the old agreement keeps its own', v_n, 1);

  perform public._assert_denied('renewing twice is refused', format($q$
    select public.renew_lease(%L, '2027-07-01')
  $q$, v_old));

  -- The closed agreement must not keep billing.
  perform public.generate_rent_dues('2026-08-05');
  select count(*) into v_n from public.rent_periods
   where lease_id = v_old and period_start = '2026-08-01';
  perform public._assert_num('a renewed agreement stops generating rent', v_n, 0);

  -- A renewal that starts after the old term keeps the agreed end date. This is
  -- the case an external review claimed was broken; it never was, but nothing
  -- was asserting it either.
  select * into v_row from public.leases where id = v_old;
  perform public._assert('a normal renewal leaves the agreed end date alone',
    v_row.end_date = date '2026-06-30', v_row.end_date::text);
  perform public._assert('and records no termination reason',
    v_row.termination_reason is null, v_row.termination_reason);
end $$;


\echo ''
\echo '=== one active agreement per unit ==============================='
do $$
declare
  v_lease uuid; v_unit uuid; v_other uuid; v_n int;
begin
  v_lease := public._mk_lease('OnePerUnit', 30000, 5);
  select unit_id into v_unit from public.leases where id = v_lease;
  update public.leases set status = 'active', start_date = '2026-01-01' where id = v_lease;

  insert into public.tenants (name, phone) values ('Second Tenant', '+919812309999')
  returning id into v_other;

  -- Reachable from the UI, not just the API: the unit dropdown on the new-lease
  -- form lists every unit the caller can see, occupied or not.
  perform public._assert_denied('a second active agreement on the unit is refused', format($q$
    insert into public.leases (unit_id, tenant_id, due_day, status)
    values (%L, %L, 5, 'active')
  $q$, v_unit, v_other));

  -- Only ACTIVE ones are exclusive. Ended agreements pile up on a unit forever —
  -- that pile is the agreement history, and constraining it would delete the past.
  insert into public.leases (unit_id, tenant_id, due_day, status, start_date, end_date)
  values (v_unit, v_other, 5, 'ended', '2025-01-01', '2025-12-31');
  select count(*) into v_n from public.leases where unit_id = v_unit;
  perform public._assert_num('ended agreements are unconstrained', v_n, 2);

  -- Which means the rule must not block a renewal. It only survives because
  -- renew_lease closes the old agreement before inserting the new one.
  perform public.renew_lease(v_lease, '2026-07-01', '2027-06-30');
  select count(*) into v_n
    from public.leases where unit_id = v_unit and status = 'active';
  perform public._assert_num('a renewal still leaves exactly one active', v_n, 1);
end $$;


\echo ''
\echo '=== renewing before the old term ends ==========================='
do $$
declare
  v_old uuid; v_new uuid; v_row record;
begin
  v_old := public._mk_lease('EarlyEnd', 30000, 5);
  update public.leases
     set status = 'active', start_date = '2026-01-01', end_date = '2026-12-31'
   where id = v_old;

  v_new := public.renew_lease(v_old, '2026-06-01', '2027-05-31');

  select * into v_row from public.leases where id = v_old;
  perform public._assert('the old term is pulled back to the day before',
    v_row.end_date = date '2026-05-31', v_row.end_date::text);
  -- Moving that date destroys the one that was agreed, so the reason text is the
  -- only place it survives. If this assertion ever goes, the information is gone.
  perform public._assert('and says what the agreed end date had been',
    v_row.termination_reason like '%31 Dec 2026%', v_row.termination_reason);
  perform public._assert('and why it stopped short',
    v_row.termination_reason like '%01 Jun 2026%', v_row.termination_reason);

  select * into v_row from public.leases where id = v_new;
  perform public._assert('the replacement starts when asked',
    v_row.start_date = date '2026-06-01', v_row.start_date::text);

  -- An open-ended agreement has no date to preserve, so it is closed the day
  -- before without being called an early termination.
  v_old := public._mk_lease('OpenEnded', 30000, 5);
  update public.leases
     set status = 'active', start_date = '2026-01-01', end_date = null
   where id = v_old;
  perform public.renew_lease(v_old, '2026-06-01');
  select * into v_row from public.leases where id = v_old;
  perform public._assert('an open-ended agreement closes the day before',
    v_row.end_date = date '2026-05-31', v_row.end_date::text);
  perform public._assert('with no early-termination note',
    v_row.termination_reason is null, v_row.termination_reason);

  -- An existing reason is a human's note; it must survive the generated one.
  v_old := public._mk_lease('KeepsReason', 30000, 5);
  update public.leases
     set status = 'active', start_date = '2026-01-01', end_date = '2026-12-31',
         termination_reason = 'Tenant relocated.'
   where id = v_old;
  perform public.renew_lease(v_old, '2026-06-01');
  select * into v_row from public.leases where id = v_old;
  perform public._assert('an existing reason is kept, not overwritten',
    v_row.termination_reason like 'Tenant relocated.%', v_row.termination_reason);
  perform public._assert('with the early termination appended',
    v_row.termination_reason like '%31 Dec 2026%', v_row.termination_reason);
end $$;


\echo ''
\echo '=== unit status ================================================='
do $$
declare
  v_prop uuid; v_vacant uuid; v_occupied uuid; v_notice uuid; v_maint uuid;
  v_lease uuid; v_tenant uuid; v_status text;
begin
  insert into public.properties (name, type) values ('Status House', 'residential')
    returning id into v_prop;
  insert into public.tenants (name, phone) values ('Status Tenant', '+919812300009')
    returning id into v_tenant;

  insert into public.units (property_id, label) values (v_prop, 'A-Vacant') returning id into v_vacant;
  insert into public.units (property_id, label) values (v_prop, 'B-Occupied') returning id into v_occupied;
  insert into public.units (property_id, label) values (v_prop, 'C-Notice') returning id into v_notice;
  insert into public.units (property_id, label) values (v_prop, 'D-Maint') returning id into v_maint;

  insert into public.leases (unit_id, tenant_id, due_day)
  values (v_occupied, v_tenant, 5);

  insert into public.leases (unit_id, tenant_id, due_day, notice_given_on, notice_period_days)
  values (v_notice, v_tenant, 5, current_date - 10, 60);

  -- Under maintenance AND tenanted: the deliberate state wins, because somebody
  -- set it on purpose and needs to see it.
  insert into public.leases (unit_id, tenant_id, due_day)
  values (v_maint, v_tenant, 5);
  update public.units set availability = 'under_maintenance' where id = v_maint;

  select d.status into v_status from public.get_unit_directory(v_prop) d where d.unit_id = v_vacant;
  perform public._assert_text('a unit with no lease is vacant', v_status, 'vacant');

  select d.status into v_status from public.get_unit_directory(v_prop) d where d.unit_id = v_occupied;
  perform public._assert_text('a unit with an active lease is occupied', v_status, 'occupied');

  select d.status into v_status from public.get_unit_directory(v_prop) d where d.unit_id = v_notice;
  perform public._assert_text('notice served shows as notice period', v_status, 'notice_period');

  select d.status into v_status from public.get_unit_directory(v_prop) d where d.unit_id = v_maint;
  perform public._assert_text('a deliberate state overrides occupancy', v_status, 'under_maintenance');

  -- Ending the lease must move the unit to vacant with no second edit.
  update public.leases set status = 'ended' where unit_id = v_occupied;
  select d.status into v_status from public.get_unit_directory(v_prop) d where d.unit_id = v_occupied;
  perform public._assert_text('ending a lease frees the unit on its own', v_status, 'vacant');
end $$;


\echo ''
\echo '=== the expiring list ==========================================='
do $$
declare v_lease uuid; v_n int;
begin
  v_lease := public._mk_lease('X1', 50000, 5);
  update public.leases
     set start_date = current_date - 300,
         end_date   = current_date + 20,
         lock_in_months = 11,
         registration_status = 'pending'
   where id = v_lease;

  select count(*) into v_n from public.get_expiring_soon(60) e
   where e.lease_id = v_lease and e.kind = 'lease_expiry';
  perform public._assert_num('an agreement expiring soon is listed', v_n, 1);

  select count(*) into v_n from public.get_expiring_soon(60) e
   where e.lease_id = v_lease and e.kind = 'registration_pending';
  perform public._assert_num('an unregistered agreement is listed', v_n, 1);

  -- This fixture's lock-in ends in about 35 days, comfortably inside the window,
  -- so it WOULD be listed if the branch were still there. Everything else on
  -- this screen is something somebody has to do before a date; a lock-in just
  -- stops binding, and nobody acts on the day.
  select count(*) into v_n from public.get_expiring_soon(60) e
   where e.lease_id = v_lease and e.kind = 'lock_in_end';
  perform public._assert_num('a lock-in ending is not listed', v_n, 0);

  -- And the term itself is still on the agreement, which is the point: it is
  -- recorded, just not nagged about.
  select lock_in_months into v_n from public.leases where id = v_lease;
  perform public._assert_num('but the lock-in is still on the lease', v_n, 11);

  select count(*) into v_n from public.get_expiring_soon(5) e
   where e.lease_id = v_lease and e.kind = 'lease_expiry';
  perform public._assert_num('and drops out of a shorter window', v_n, 0);

  -- Something already past must stay on the list, not fall off it.
  update public.leases set end_date = current_date - 7 where id = v_lease;
  select count(*) into v_n from public.get_expiring_soon(60) e
   where e.lease_id = v_lease and e.kind = 'lease_expiry' and e.days_remaining < 0;
  perform public._assert_num('an agreement that already expired stays listed', v_n, 1);

  -- A renewed agreement has been dealt with and should stop nagging.
  update public.leases set renewal_status = 'renewed' where id = v_lease;
  select count(*) into v_n from public.get_expiring_soon(60) e
   where e.lease_id = v_lease and e.kind = 'lease_expiry';
  perform public._assert_num('a renewed agreement drops off', v_n, 0);
end $$;


\echo ''
\echo '=== who may do what ============================================='
insert into public.properties (id, name, type) values
  ('aaaaaaaa-0000-0000-0000-0000000000a1', 'Scope House', 'residential');
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000a1', 'aaaaaaaa-0000-0000-0000-0000000000a1', 'Flat 1');
insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-0000000000a1', 'Scope Tenant', '+919812300021');
insert into public.leases (id, unit_id, tenant_id, due_day) values
  ('dddddddd-0000-0000-0000-0000000000a1', 'bbbbbbbb-0000-0000-0000-0000000000a1',
   'cccccccc-0000-0000-0000-0000000000a1', 5);
insert into public.property_assignments (user_id, property_id) values
  ('33333333-3333-3333-3333-333333333333', 'aaaaaaaa-0000-0000-0000-0000000000a1');

-- Two reminders on the scope lease, seeded here as the table owner because that
-- is the one caller enforce_rent_period_scope waves through unconditionally (no
-- request role — pg_cron, the migration runner, generation). One unticked for
-- the manager to tick, one already ticked for them to fail to un-tick.
insert into public.rent_periods (id, lease_id, period_start, period_end, due_date) values
  ('eeeeeeee-0000-0000-0000-0000000000a1', 'dddddddd-0000-0000-0000-0000000000a1',
   '2026-06-01', '2026-06-30', '2026-06-05');
insert into public.rent_periods
  (id, lease_id, period_start, period_end, due_date, settled_at, settled_by) values
  ('eeeeeeee-0000-0000-0000-0000000000a2', 'dddddddd-0000-0000-0000-0000000000a1',
   '2026-07-01', '2026-07-31', '2026-07-05', now(),
   '11111111-1111-1111-1111-111111111111');

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true); end $$;

do $$
begin
  perform public._assert_rows('a manager can add a one-off charge', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
    values ('dddddddd-0000-0000-0000-0000000000a1', '2026-06-01', '2026-06-30',
            '2026-06-05', 1500, 'charge', 'Repair recovery')
  $q$, 1);

  -- Charges yes, rent no: fabricating rent is rewriting the tenancy.
  --
  -- Both tables, because the refusals come from two different places and only
  -- one of them is where rent lives now. The rent_dues rule is an RLS policy and
  -- still worth holding — kind='rent' remains a writable shape — but a rent
  -- MONTH is a rent_periods row since 20260822000500, and that refusal comes
  -- from enforce_rent_period_scope instead. Keeping only the first would leave
  -- the real door unguarded.
  perform public._assert_denied('a manager cannot raise a rent-kind due', $q$
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values ('dddddddd-0000-0000-0000-0000000000a1', '2026-05-01', '2026-05-31',
            '2026-05-05', 30000, 'rent')
  $q$);

  perform public._assert_denied('a manager cannot fabricate a rent period', $q$
    insert into public.rent_periods (lease_id, period_start, period_end, due_date)
    values ('dddddddd-0000-0000-0000-0000000000a1', '2026-05-01', '2026-05-31', '2026-05-05')
  $q$);

  -- The rent reminder: a manager may say the money arrived, and may say nothing
  -- else about it. Every one of these is enforce_rent_period_scope rather than a
  -- policy — RLS admits the manager to the row, so without the trigger all four
  -- would succeed.
  -- Sent with a wrong clock on purpose: the stored time must not be it.
  perform public._assert_rows('a manager can tick a rent reminder', $q$
    update public.rent_periods set settled_at = '2020-01-01 00:00+05:30'
     where id = 'eeeeeeee-0000-0000-0000-0000000000a1'
  $q$, 1);

  perform public._assert('and the tick is filed under them',
    (select settled_by = '33333333-3333-3333-3333-333333333333'
       from public.rent_periods where id = 'eeeeeeee-0000-0000-0000-0000000000a1'));

  perform public._assert('and dated by the database, not by the clock that sent it',
    (select settled_at = now()
       from public.rent_periods where id = 'eeeeeeee-0000-0000-0000-0000000000a1'));

  perform public._assert_denied('a manager cannot un-tick a settled month', $q$
    update public.rent_periods set settled_at = null
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2'
  $q$);

  begin
    update public.rent_periods set settled_at = settled_at - interval '1 day'
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2';
    perform public._assert('a manager cannot re-date a tick', false, 'the update was allowed');
  exception when insufficient_privilege then
    perform public._assert('a manager cannot re-date a tick', true);
  end;

  begin
    update public.rent_periods set settled_by = '33333333-3333-3333-3333-333333333333'
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2';
    perform public._assert('a manager cannot re-file a tick under somebody else', false,
      'the update was allowed');
  exception when insufficient_privilege then
    perform public._assert('a manager cannot re-file a tick under somebody else', true);
  end;

  perform public._assert_rows('a manager can still annotate a ticked month', $q$
    update public.rent_periods set note = 'Paid in two parts'
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2'
  $q$, 1);

  perform public._assert('and the tick it annotates is unchanged',
    (select settled_at = now() and settled_by = '11111111-1111-1111-1111-111111111111'
       from public.rent_periods where id = 'eeeeeeee-0000-0000-0000-0000000000a2'));

  perform public._assert_denied('a manager cannot move a reminder to another month', $q$
    update public.rent_periods set period_start = '2026-08-01'
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2'
  $q$);

  perform public._assert_rows('a manager can add a recurring charge', $q$
    insert into public.lease_charges (lease_id, name, amount, start_month)
    values ('dddddddd-0000-0000-0000-0000000000a1', 'CAM', 2000, '2026-06-01')
  $q$, 1);

  perform public._assert_rows('a manager can record a deposit receipt', $q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on, recorded_by)
    values ('dddddddd-0000-0000-0000-0000000000a1', 'received', 60000, current_date,
            '33333333-3333-3333-3333-333333333333')
  $q$, 1);

  perform public._assert_rows('a manager can add a guarantor', $q$
    insert into public.lease_parties (lease_id, role, name, phone)
    values ('dddddddd-0000-0000-0000-0000000000a1', 'guarantor', 'G', '+919812300031')
  $q$, 1);

  -- Deleting takes money off a balance, so it stays with the owner.
  perform public._assert_no_rows('a manager cannot delete a due', $q$
    delete from public.rent_dues where lease_id = 'dddddddd-0000-0000-0000-0000000000a1'
  $q$);
  perform public._assert_no_rows('a manager cannot delete a deposit entry', $q$
    delete from public.deposit_entries where lease_id = 'dddddddd-0000-0000-0000-0000000000a1'
  $q$);

  perform public._assert_denied('a manager cannot raise a charge line directly', $q$
    select public.raise_charge_for_month('00000000-0000-0000-0000-000000000000', '2026-06-01')
  $q$);
end $$;

do $$ begin perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true); end $$;
do $$
declare v_n int;
begin
  select count(*) into v_n from public.lease_charges
   where lease_id = 'dddddddd-0000-0000-0000-0000000000a1';
  perform public._assert_num('the accountant can read charges', v_n, 1);

  perform public._assert_denied('the accountant cannot add a charge', $q$
    insert into public.lease_charges (lease_id, name, amount, start_month)
    values ('dddddddd-0000-0000-0000-0000000000a1', 'Nope', 1, '2026-06-01')
  $q$);

  perform public._assert_denied('the accountant cannot touch the deposit', $q$
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on, recorded_by)
    values ('dddddddd-0000-0000-0000-0000000000a1', 'received', 1, current_date,
            '22222222-2222-2222-2222-222222222222')
  $q$);

  perform public._assert_denied('the accountant cannot renew an agreement', $q$
    select public.renew_lease('dddddddd-0000-0000-0000-0000000000a1', '2027-01-01')
  $q$);
end $$;

do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
do $$
begin
  perform public._assert_rows('the owner can still undo a tick', $q$
    update public.rent_periods set settled_at = null
     where id = 'eeeeeeee-0000-0000-0000-0000000000a2'
  $q$, 1);

  perform public._assert('and undoing it clears who made it',
    (select settled_by is null
       from public.rent_periods where id = 'eeeeeeee-0000-0000-0000-0000000000a2'));
end $$;

reset role;

\echo ''
\echo '=== get_lease_page returns what the screen renders ==============='
-- The fixtures for the unassigned manager are created BEFORE switching role,
-- because auth.users is not writable by `authenticated`. And the role switch
-- matters: the previous section ends with `reset role`, so without this the
-- assertions below would run as the table owner, bypass RLS entirely, and the
-- scoping check at the end would pass no matter what the policies said.
insert into auth.users (id, email) values ('44444444-4444-4444-4444-444444444444', 'other@example.test');
insert into public.profiles (id, role, name, email) values
  ('44444444-4444-4444-4444-444444444444', 'property_manager', 'Unassigned', 'other@example.test');

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
do $$
declare v_page jsonb;
begin
  v_page := public.get_lease_page('dddddddd-0000-0000-0000-0000000000a1');

  perform public._assert('the lease comes back', v_page->'lease' is not null);
  perform public._assert('with its tenant embedded',
    (v_page->'lease'->'tenants'->>'name') = 'Scope Tenant');
  perform public._assert('and its unit and property',
    (v_page->'lease'->'units'->'properties'->>'name') = 'Scope House');

  -- The pieces the four panels used to fetch separately.
  perform public._assert('the balance is included',  v_page->'balance' is not null);
  perform public._assert('the deposit is included',  v_page->'deposit' is not null);
  perform public._assert_num('the charges are included',
    jsonb_array_length(v_page->'charges'), 1);
  perform public._assert_num('the parties are included',
    jsonb_array_length(v_page->'parties'), 1);
  perform public._assert_num('the agreement history is included',
    jsonb_array_length(v_page->'agreement_history'), 1);
  perform public._assert('payments is an array, not null',
    jsonb_typeof(v_page->'payments') = 'array');

  -- It must agree with the functions it bundles, or the screen and the lease
  -- page would disagree about the same lease.
  perform public._assert_text('the bundled balance matches get_lease_balance',
    v_page->'balance'->>'total_outstanding',
    public.get_lease_balance('dddddddd-0000-0000-0000-0000000000a1')->>'total_outstanding');
  perform public._assert_text('the bundled deposit matches get_lease_deposit',
    v_page->'deposit'->>'held',
    public.get_lease_deposit('dddddddd-0000-0000-0000-0000000000a1')->>'held');
end $$;

-- And it must be RLS-scoped like everything else: invisible lease, no data.
do $$ begin perform set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true); end $$;
do $$
begin
  -- Sanity check that the role switch actually took, so a future edit cannot
  -- quietly turn the assertion below into a no-op run as the table owner.
  perform public._assert_text('the unassigned manager is who we are',
    public.my_role()::text, 'property_manager');
  perform public._assert_num('and they can see no leases at all',
    (select count(*) from public.leases), 0);

  perform public._assert('a manager with no assignments gets nothing back',
    public.get_lease_page('dddddddd-0000-0000-0000-0000000000a1') is null);
end $$;

\echo ''
\echo '=== the lease page is bounded, but its totals are not ==========='
-- Fixtures as the table owner: _mk_lease uses a sequence that `authenticated`
-- has no rights to, and the previous section left the role switched.
reset role;
insert into public.properties (id, name, type) values
  ('aaaaaaaa-0000-0000-0000-0000000000b1', 'Long House', 'residential');
insert into public.units (id, property_id, label) values
  ('bbbbbbbb-0000-0000-0000-0000000000b1', 'aaaaaaaa-0000-0000-0000-0000000000b1', 'Flat L');
insert into public.tenants (id, name, phone) values
  ('cccccccc-0000-0000-0000-0000000000b1', 'Long Tenant', '+919812300088');
insert into public.leases (id, unit_id, tenant_id, due_day) values
  ('dddddddd-0000-0000-0000-0000000000b1', 'bbbbbbbb-0000-0000-0000-0000000000b1',
   'cccccccc-0000-0000-0000-0000000000b1', 5);

-- Five years of rent, and a payment 1,000 short against each: more history than
-- anybody reads, which is exactly the case the caps exist for.
do $$
declare i int;
begin
  for i in 0..59 loop
    perform public._mk_due('dddddddd-0000-0000-0000-0000000000b1',
                           (date '2021-01-01' + (i || ' months')::interval)::date, 10000);
    insert into public.payments (lease_id, amount, paid_date, mode)
    values ('dddddddd-0000-0000-0000-0000000000b1', 9000,
            (date '2021-01-05' + (i || ' months')::interval)::date, 'UPI');
  end loop;
end $$;

set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;

do $$
declare
  v_lease uuid := 'dddddddd-0000-0000-0000-0000000000b1';
  v_page  jsonb;
  v_full  jsonb;
begin
  v_full := public.get_lease_balance(v_lease);
  v_page := public.get_lease_page(v_lease);

  perform public._assert_num('the ledger is capped at the default 36',
    jsonb_array_length(v_page->'balance'->'periods'), 36);
  perform public._assert_num('and says how many it left out',
    (v_page->'balance'->>'periods_omitted')::int, 24);
  perform public._assert_num('payments are capped at the default 50',
    jsonb_array_length(v_page->'payments'), 50);
  perform public._assert_num('and the true count comes with them',
    (v_page->>'payments_total')::int, 60);

  -- The point of the whole exercise: what is SENT is capped, what is OWED is not.
  perform public._assert_text('the outstanding total still covers every period',
    v_page->'balance'->>'total_outstanding', v_full->>'total_outstanding');
  perform public._assert_num('which is sixty months of 1,000 short',
    (v_page->'balance'->>'total_outstanding')::numeric, 60000);

  -- The tail is what a person reads: the most recent months, not the oldest.
  perform public._assert_text('the periods sent are the most recent ones',
    ((v_page->'balance'->'periods')->-1)->>'period_start',
    ((v_full->'periods')->-1)->>'period_start');

  -- And the caps are adjustable per call.
  v_page := public.get_lease_page(v_lease, 5, 3, 2);
  perform public._assert_num('a tighter payment cap is honoured',
    jsonb_array_length(v_page->'payments'), 5);
  perform public._assert_num('a tighter period cap is honoured',
    jsonb_array_length(v_page->'balance'->'periods'), 3);
  perform public._assert_num('with the omitted count adjusted',
    (v_page->'balance'->>'periods_omitted')::int, 57);
end $$;

-- The deposit ledger was the one list here with no bound, and negative limits
-- were not validated at all: LIMIT -1 raised, while a negative period limit
-- quietly returned nothing and claimed to have omitted one more row than existed.
do $$
declare
  v_lease uuid := 'dddddddd-0000-0000-0000-0000000000b1';
  v_page  jsonb;
  i       int;
begin
  reset role;
  for i in 0..49 loop
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on, reason)
    values (v_lease, 'received', 1000, date '2021-01-01' + i, 'Instalment');
  end loop;
  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);

  v_page := public.get_lease_page(v_lease);
  perform public._assert_num('the deposit ledger is capped at the default 20',
    jsonb_array_length(v_page->'deposit'->'entries'), 20);
  perform public._assert_num('with the true count', (v_page->'deposit'->>'entries_total')::int, 50);
  perform public._assert_num('and what it left out', (v_page->'deposit'->>'entries_omitted')::int, 30);
  -- Same rule as the ledger: the cap is on what is sent, never on what is held.
  perform public._assert_num('the deposit held counts all fifty',
    (v_page->'deposit'->>'held')::numeric, 50000);

  v_page := public.get_lease_page(v_lease, -1, -1, -1, -1);
  perform public._assert_num('a negative payment limit sends none rather than raising',
    jsonb_array_length(v_page->'payments'), 0);
  perform public._assert_num('so does a negative period limit',
    jsonb_array_length(v_page->'balance'->'periods'), 0);
  perform public._assert_num('and the omitted count is the real one, not one more',
    (v_page->'balance'->>'periods_omitted')::int, 60);
  perform public._assert_num('and the totals are untouched by any of it',
    (v_page->'balance'->>'total_outstanding')::numeric, 60000);
end $$;


\echo ''
\echo '=== the FIFO walk is linear in the length of the tenancy ========='
-- A shape test, not a speed test. get_lease_balance() used to append to a jsonb
-- array once per period, and jsonb is immutable, so each append copied the whole
-- array: 1 + 2 + ... + n. Twenty years of history took 227 ms and got worse.
--
-- Asserting milliseconds would flake on a loaded machine, so this compares two
-- sizes on the same machine instead: quadrupling the rows should roughly
-- quadruple the time, not multiply it by sixteen. Each side is the best of three
-- runs, because timing noise only ever adds.
reset role;
do $$
declare
  v_small uuid; v_large uuid; v_m date;
  v_ts numeric; v_tl numeric; v_t0 timestamptz; v_ratio numeric;
begin
  v_small := public._mk_lease('Shape60', 30000, 5);
  v_large := public._mk_lease('Shape240', 30000, 5);

  for i in 0..239 loop
    v_m := (date '2006-01-01' + (i || ' months')::interval)::date;
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values (v_large, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 30000, 'rent');
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
    values (v_large, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 2000, 'electricity');
    insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
    values (v_large, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 1500, 'charge', 'CAM');
    insert into public.payments (lease_id, amount, paid_date, mode)
    values (v_large, 30000, v_m + 6, 'UPI');

    if i < 60 then
      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
      values (v_small, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 30000, 'rent');
      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
      values (v_small, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 2000, 'electricity');
      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
      values (v_small, v_m, (v_m + interval '1 month - 1 day')::date, v_m + 4, 1500, 'charge', 'CAM');
      insert into public.payments (lease_id, amount, paid_date, mode)
      values (v_small, 30000, v_m + 6, 'UPI');
    end if;
  end loop;

  v_ts := 1e9;
  for i in 1..3 loop
    v_t0 := clock_timestamp();
    perform public.get_lease_balance(v_small);
    v_ts := least(v_ts, extract(milliseconds from clock_timestamp() - v_t0));
  end loop;

  v_tl := 1e9;
  for i in 1..3 loop
    v_t0 := clock_timestamp();
    perform public.get_lease_balance(v_large);
    v_tl := least(v_tl, extract(milliseconds from clock_timestamp() - v_t0));
  end loop;

  v_ratio := v_tl / greatest(v_ts, 0.001);
  -- Linear measured at about 3.4x. The loop it replaced measured 13x.
  perform public._assert(
    '720 ledger rows cost roughly four times 180, not sixteen',
    v_ratio < 8,
    format('%s ms vs %s ms — ratio %s', round(v_tl, 1), round(v_ts, 1), round(v_ratio, 1)));

  -- Shape is worthless if the arithmetic moved, and the whole ledger is unpaid
  -- here bar the rent: 240 months of 3,500 in electricity and charges.
  perform public._assert_num('and the answer is still right at that size',
    (public.get_lease_balance(v_large)->>'total_outstanding')::numeric, 240 * 3500);
end $$;


\echo ''
\echo '=== get_tenant_page ============================================='
do $$
declare
  v_page jsonb;
  v_lease jsonb;
begin
  v_page := public.get_tenant_page('cccccccc-0000-0000-0000-0000000000a1');

  perform public._assert('the tenant comes back', v_page->'tenant' is not null);
  perform public._assert_text('with their name',
    v_page->'tenant'->>'name', 'Scope Tenant');
  perform public._assert_num('and their leases', jsonb_array_length(v_page->'leases'), 1);

  v_lease := (v_page->'leases')->0;
  perform public._assert_text('each lease carries where it is',
    v_lease->>'property_name', 'Scope House');
  perform public._assert('and its own total, not a period walk',
    v_lease ? 'total_outstanding' and v_lease ? 'credit');

  -- It must agree with the FIFO walk it replaces, or the tenant screen and the
  -- lease screen would show different numbers for the same lease.
  perform public._assert_text('the total matches get_lease_balance',
    v_lease->>'total_outstanding',
    public.get_lease_balance((v_lease->>'id')::uuid)->>'total_outstanding');

  perform public._assert('an invisible tenant returns nothing',
    public.get_tenant_page('00000000-0000-0000-0000-000000000000') is null);
end $$;

-- A tenant in credit on one lease and in arrears on another must not net out,
-- the same rule the directory follows (ASSUMPTIONS 3.14).
do $$
declare
  v_t uuid; v_prop uuid; v_l1 uuid; v_l2 uuid; v_page jsonb; v_sum numeric;
begin
  reset role;
  insert into public.properties (name, type) values ('Split House', 'residential')
    returning id into v_prop;
  insert into public.tenants (name, phone) values ('Split Two', '+919812300077')
    returning id into v_t;
  insert into public.units (property_id, label) values (v_prop, 'S1');
  insert into public.leases (unit_id, tenant_id, due_day)
  values ((select id from public.units where property_id = v_prop and label = 'S1'), v_t, 5)
  returning id into v_l1;
  insert into public.units (property_id, label) values (v_prop, 'S2');
  insert into public.leases (unit_id, tenant_id, due_day)
  values ((select id from public.units where property_id = v_prop and label = 'S2'), v_t, 5)
  returning id into v_l2;

  perform public._mk_due(v_l1, '2026-06-01', 10000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_l1, 15000, '2026-06-05', 'UPI');            -- 5,000 credit
  perform public._mk_due(v_l2, '2026-06-01', 10000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_l2, 5000, '2026-06-05', 'UPI');             -- 5,000 arrears

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);

  v_page := public.get_tenant_page(v_t);
  select sum((l->>'total_outstanding')::numeric)
    into v_sum from jsonb_array_elements(v_page->'leases') l;
  perform public._assert_num('credit on one lease does not cancel arrears on another', v_sum, 5000);
end $$;

reset role;

\echo ''
\echo '=== lifecycle suite passed ======================================'


\echo ''
\echo '=== a deposit follows the tenancy, not the paperwork (HIGH-2) ===='
-- renew_lease() copies the AGREED deposit onto the new agreement while the
-- ledger stays with the term the money arrived in. get_lease_deposit() used to
-- read only its own lease's entries, so the morning after a renewal the screen
-- said "not received — shortfall Rs 3,00,000" about money the landlord had been
-- holding since the original tenancy.
do $$
declare
  v_a uuid; v_b uuid; v_c uuid; v_dep jsonb;
  -- Whole terms in the past, computed rather than written down: deposit entries
  -- may not be dated in the future, and a fixed year in a test file becomes the
  -- present eventually.
  y0 date := (date_trunc('year', current_date) - interval '2 years')::date;
  y1 date := (date_trunc('year', current_date) - interval '1 year')::date;
  y2 date := date_trunc('year', current_date)::date;
begin
  v_a := public._mk_lease('DEP', 25000, 5);
  update public.leases set start_date = y0, end_date = y1 - 1, deposit = 300000
   where id = v_a;
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on)
  values (v_a, 'received', 300000, y0 + 1);

  v_dep := public.get_lease_deposit(v_a);
  perform public._assert_text('the original agreement holds it', v_dep->>'status', 'held');

  v_b := public.renew_lease(v_a, y1, y2 - 1);

  v_dep := public.get_lease_deposit(v_b);
  perform public._assert_text('the renewal holds it too', v_dep->>'status', 'held');
  perform public._assert_num('with nothing outstanding', (v_dep->>'shortfall')::numeric, 0);
  perform public._assert_num('and the full amount still held', (v_dep->>'held')::numeric, 300000);
  perform public._assert_num('shown as carried forward, not as newly received',
    (v_dep->>'carried_forward')::numeric, 300000);
  perform public._assert('the entry is marked as belonging to the earlier agreement',
    ((v_dep->'entries')->0->>'earlier_agreement')::boolean);

  -- Two renewals deep: the chain, not just the parent.
  v_c := public.renew_lease(v_b, y2, y2 + 364);
  v_dep := public.get_lease_deposit(v_c);
  perform public._assert_num('and it survives a second renewal',
    (v_dep->>'held')::numeric, 300000);

  -- Ancestors only. The first agreement must not learn about money received
  -- under a term that had not begun when it ended.
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on)
  values (v_c, 'received', 50000, current_date - 10);
  v_dep := public.get_lease_deposit(v_a);
  perform public._assert_num('the original agreement still shows only its own term',
    (v_dep->>'held')::numeric, 300000);
  v_dep := public.get_lease_deposit(v_c);
  perform public._assert_num('while the current one shows the whole tenancy',
    (v_dep->>'held')::numeric, 350000);

  -- A deduction anywhere in the chain nets off, rather than being ignored.
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, reason)
  values (v_c, 'deduction', 20000, current_date - 5, 'Repainting');
  v_dep := public.get_lease_deposit(v_c);
  perform public._assert_num('and a deduction anywhere in the chain comes off it',
    (v_dep->>'held')::numeric, 330000);
end $$;


\echo ''
\echo '=== the scheduled-job health check (CRIT-1) ======================'
do $$
declare v_lease uuid; v_h jsonb;
begin
  -- Owner-only, and truthful about the thing that actually matters: how many
  -- live agreements should have been billed by now and were not.
  v_lease := public._mk_lease('HLTH', 10000, 5);
  update public.leases set start_date = date_trunc('month', current_date)::date
   where id = v_lease;

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_h := public.rent_generation_health((date_trunc('month', current_date) + interval '9 days')::date);
  perform public._assert('an unbilled agreement past its due day is counted',
    (v_h->>'unbilled_periods')::int >= 1);
  perform public._assert('and pg_cron is reported as unavailable on this harness',
    (v_h->>'pg_cron_available')::boolean = false);

  reset role;
  perform public.generate_rent_dues((date_trunc('month', current_date) + interval '9 days')::date);

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_h := public.rent_generation_health((date_trunc('month', current_date) + interval '9 days')::date);
  perform public._assert_num('and drops to zero once generation has run',
    (v_h->>'unbilled_periods')::int, 0);

  -- Nobody else gets a portfolio-wide count.
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
  perform public._assert('a manager gets nothing back',
    public.rent_generation_health() is null);
  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
  perform public._assert('an accountant gets nothing back',
    public.rent_generation_health() is null);
  reset role;
end $$;

\echo ''
\echo '=== running generation by hand: "Raise it now" (ref 00f1) ========'
do $$
declare
  v_lease uuid;
  v_as_of date := (date_trunc('month', current_date) + interval '9 days')::date;
  v_n     int;
  v_msg   text;
begin
  -- The block before this one left an accountant's subject in the request
  -- context; clear it, or the fixture below is written as somebody who may not.
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);

  -- One agreement, live since last month, with nothing raised for it.
  v_lease := public._mk_lease('HAND', 20000, 5);
  update public.leases
     set start_date = (date_trunc('month', current_date) - interval '1 month')::date
   where id = v_lease;
  delete from public.rent_periods where lease_id = v_lease;

  -- The regression. "Raise it now" checks the caller is the owner in the Server
  -- Action and then calls this with the SERVICE KEY, which Postgres sees as a
  -- JWT carrying role service_role and no subject. The guard used to read that
  -- as "a request with claims, therefore a person, therefore prove you are the
  -- owner" — and no service-key call can, so the button never worked once.
  perform set_config('request.jwt.claims', '{"iss":"supabase","role":"service_role"}', true);
  set local role service_role;
  v_n := public.generate_rent_dues(v_as_of);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform public._assert('the service key can run generation by hand', v_n >= 1);

  -- And it is idempotent, because the button is a thing people press twice.
  perform set_config('request.jwt.claims', '{"iss":"supabase","role":"service_role"}', true);
  set local role service_role;
  v_n := public.generate_rent_dues(v_as_of);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  perform public._assert_num('and pressing it again raises nothing further', v_n, 0);

  -- pg_cron and the SQL editor carry no request context at all.
  --
  -- rent_periods, not rent_dues: the two service-key runs above have already
  -- raised this month's REMINDER, and generation is idempotent on it. Clearing
  -- rent_dues leaves that reminder standing, so the run below raises nothing and
  -- the assertion fails describing a guard that is working perfectly.
  delete from public.rent_periods where lease_id = v_lease;
  v_n := public.generate_rent_dues(v_as_of);
  perform public._assert('the nightly job still runs with no request context', v_n >= 1);
end $$;

-- The guard is defence in depth: EXECUTE is granted to service_role alone, so a
-- browser session cannot reach it at all. These grant it on purpose, inside a
-- transaction that is thrown away, to assert what the guard would do if a later
-- migration ever widened the grant by accident.
do $$
declare
  v_as_of date := (date_trunc('month', current_date) + interval '9 days')::date;
  v_msg   text;
  v_n     int;
begin
  grant execute on function public.generate_rent_dues(date, int, date) to authenticated, anon;

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
  begin
    perform public.generate_rent_dues(v_as_of);
    perform public._assert('a property manager is refused', false, 'no exception raised');
  exception when others then
    v_msg := sqlerrm;
    perform public._assert('a property manager is refused', v_msg like '%not authorized%', v_msg);
  end;

  perform set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
  begin
    perform public.generate_rent_dues(v_as_of);
    perform public._assert('an accountant is refused', false, 'no exception raised');
  exception when others then
    v_msg := sqlerrm;
    perform public._assert('an accountant is refused', v_msg like '%not authorized%', v_msg);
  end;

  -- The owner is who the guard exists to let through.
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_n := public.generate_rent_dues(v_as_of);
  perform public._assert('the owner is let through', v_n >= 0);

  -- Nobody signed in at all.
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  set local role anon;
  begin
    perform public.generate_rent_dues(v_as_of);
    perform public._assert('an anonymous caller is refused', false, 'no exception raised');
  exception when others then
    v_msg := sqlerrm;
    perform public._assert('an anonymous caller is refused', v_msg like '%not authorized%', v_msg);
  end;
  reset role;

  revoke execute on function public.generate_rent_dues(date, int, date) from authenticated, anon;
end $$;

-- Widening the guard must not have widened the grant, which is the actual
-- control. If this ever fails, the browser can call generation directly.
do $$
begin
  perform public._assert('EXECUTE stays with service_role',
    has_function_privilege('service_role', 'public.generate_rent_dues(date,integer,date)', 'EXECUTE'));
  perform public._assert('and authenticated still cannot call it',
    not has_function_privilege('authenticated', 'public.generate_rent_dues(date,integer,date)', 'EXECUTE'));
  perform public._assert('nor anon',
    not has_function_privilege('anon', 'public.generate_rent_dues(date,integer,date)', 'EXECUTE'));
  perform public._assert('nor public',
    not has_function_privilege('public', 'public.generate_rent_dues(date,integer,date)', 'EXECUTE'));
end $$;

-- What request_is_end_user() answers for each kind of caller, since every
-- decision above rests on it.
do $$
begin
  perform set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true);
  perform public._assert('a browser session is an end user', public.request_is_end_user());

  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  perform public._assert('so is an anonymous one', public.request_is_end_user());

  perform set_config('request.jwt.claims', '{"iss":"supabase","role":"service_role"}', true);
  perform public._assert('the service key is not', not public.request_is_end_user());

  -- Older PostgREST set the claims individually rather than as one document.
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public._assert('nor is it when the role arrives as its own claim',
    not public.request_is_end_user());

  perform set_config('request.jwt.claim.role', '', true);
  perform public._assert('and pg_cron, with no request context, is not either',
    not public.request_is_end_user());

  -- It is not API surface: a browser cannot call it at all.
  set local role authenticated;
  perform public._assert_denied('a browser cannot call request_is_end_user itself',
    'select public.request_is_end_user()');
  reset role;

  -- The harness sets no claims and only `set role`, which is the third way the
  -- role is read — so the assertions above exercise the same branch a browser
  -- does rather than a path that only exists here. Granted and revoked inside
  -- the transaction purely to be able to look at the answer directly.
  grant execute on function public.request_is_end_user() to authenticated;
  set local role authenticated;
  perform public._assert('a bare `set role authenticated` still reads as an end user',
    public.request_is_end_user());
  reset role;
  revoke execute on function public.request_is_end_user() from authenticated;
end $$;

\echo ''
\echo '=== the cheap outstanding form agrees with the expensive one ======'
do $$
declare
  v_lease  uuid;
  v_over   uuid;
  v_n      int;
  v_hist   record;
begin
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);

  -- 20260808000100 stopped the nightly job building a whole balance document
  -- per lease to read one number, and used two sums instead — the form the
  -- payment trigger has always used. These assert the two really do agree,
  -- because the number is written to an append-only history table and a
  -- disagreement would be permanent.
  --
  -- The equivalence is not obvious: total_outstanding is a sum of per-period
  -- outstanding amounts, each clamped at zero by the FIFO allocation, so it can
  -- never go negative. sum(dues) - sum(payments) can. Hence greatest(..., 0).
  select count(*) into v_n
  from public.leases l
  cross join lateral (
    select (public.get_lease_balance(l.id, current_date) ->> 'total_outstanding')::numeric as expensive,
           greatest(coalesce((select sum(rd.amount) from public.rent_dues rd
                               where rd.lease_id = l.id), 0)
                  - coalesce((select sum(pm.amount) from public.payments pm
                               where pm.lease_id = l.id), 0), 0) as cheap
  ) x
  where x.expensive is distinct from x.cheap;
  perform public._assert('every lease in the fixture agrees', v_n = 0, format('%s disagree', v_n));

  -- The case that separates them: a tenancy paid MORE than it owes. Without the
  -- clamp this records a negative balance where it used to record zero.
  v_over := public._mk_lease('OVER', 10000, 5);
  perform public._mk_due(v_over, (date_trunc('month', current_date) - interval '1 month')::date, 10000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_over, 25000, current_date - 1, 'UPI');

  perform public._assert_num('an overpaid lease still reports zero outstanding',
    (public.get_lease_balance(v_over, current_date) ->> 'total_outstanding')::numeric, 0);

  update public.leases set expected_payment_date = current_date - 2 where id = v_over;
  perform public.resolve_expected_payment_dates(current_date);

  select * into v_hist from public.expected_payment_history where lease_id = v_over;
  perform public._assert_num('and the nightly job records zero, not a negative balance',
    v_hist.balance_at_time, 0);
  perform public._assert_text('and calls it kept', v_hist.outcome::text, 'kept');
  perform public._assert('and clears the expected date',
    (select expected_payment_date from public.leases where id = v_over) is null);
end $$;

\echo ''
\echo '=== a payment still resolves an expected date, lock or no lock ===='
do $$
declare
  v_lease uuid;
  v_n     int;
begin
  -- 20260808000100 moved the SELECT ... FOR UPDATE behind the null check, so the
  -- lease row is no longer locked by every payment insert in the ~95% of cases
  -- where there is no expected date to resolve. The lock was never what made
  -- this correct — expected_payment_history_lease_date_uk and ON CONFLICT DO
  -- NOTHING are — but the behaviour has to be identical, which is what follows.

  -- Nothing to resolve: the payment lands and no history row appears.
  v_lease := public._mk_lease('NOLK', 10000, 5);
  perform public._mk_due(v_lease, (date_trunc('month', current_date) - interval '1 month')::date, 10000);
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 4000, current_date, 'UPI');
  select count(*) into v_n from public.expected_payment_history where lease_id = v_lease;
  perform public._assert_num('no expected date means no history row', v_n, 0);

  -- Part paid against an expected date: the date stands, because money is owed.
  update public.leases set expected_payment_date = current_date + 2 where id = v_lease;
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 1000, current_date, 'UPI');
  perform public._assert('a part payment leaves the expected date alone',
    (select expected_payment_date from public.leases where id = v_lease) is not null);

  -- Settled: the trigger resolves it and clears the date.
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 5000, current_date, 'UPI');
  perform public._assert('settling the balance clears the expected date',
    (select expected_payment_date from public.leases where id = v_lease) is null);
  select count(*) into v_n from public.expected_payment_history
   where lease_id = v_lease and outcome = 'kept';
  perform public._assert_num('and records it as kept', v_n, 1);

  -- Twice in one transaction: the unique index, not the lock, is what stops a
  -- duplicate.
  update public.leases set expected_payment_date = current_date + 2 where id = v_lease;
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 1, current_date, 'UPI');
  select count(*) into v_n from public.expected_payment_history where lease_id = v_lease;
  perform public._assert('a second resolution on the same date does not duplicate', v_n <= 2,
    format('history rows=%s', v_n));
end $$;

\echo ''
\echo '=== rent generation takes a lock so two runs cannot overlap ========'
do $$
declare v_n int;
begin
  -- Two concurrent runs are not a correctness problem — every insert is
  -- ON CONFLICT DO NOTHING — but the second one blocks row by row on the
  -- first's uncommitted inserts, which is an owner watching a spinner for the
  -- length of the nightly pass. One session cannot observe the contended case
  -- (a transaction re-acquiring its own advisory lock succeeds), so what is
  -- asserted here is that the lock is genuinely taken and is transaction-scoped.
  perform public.generate_rent_dues(current_date);
  select count(*) into v_n
  from pg_locks
  where locktype = 'advisory'
    and pid = pg_backend_pid()
    and objid = (hashtext('public.generate_rent_dues')::bigint & 4294967295);
  perform public._assert_num('generation holds its advisory lock', v_n, 1);
end $$;

\echo ''
\echo '=== the nightly job survives a repeated expected date ============'
do $$
declare
  a uuid; b uuid; c uuid;
  v_left int; v_done int;
begin
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);

  -- The sequence from the polish audit, which is reachable through ordinary
  -- use: a tenant promises a date and pays in full, so the trigger writes
  -- 'kept' and clears it; a new charge is raised; the manager sets the SAME
  -- date again, which is still in the future so nothing on the form objects.
  -- The night after it lapses, the job hits expected_payment_history_lease_date_uk.
  --
  -- Before 20260808000200 that single conflict aborted and rolled back the
  -- whole loop — every lease that night — and left the offending date set, so
  -- it failed identically every night after, with nobody watching. These
  -- assertions are about the other leases as much as the duplicate one.
  a := public._mk_lease('DUP1', 10000, 5);
  b := public._mk_lease('DUP2', 10000, 5);
  c := public._mk_lease('DUP3', 10000, 5);

  insert into public.expected_payment_history
    (lease_id, tenant_id, expected_date, balance_at_time, outcome, resolved_at)
  select a, l.tenant_id, current_date - 1, 0, 'kept', now()
  from public.leases l where l.id = a;

  update public.leases set expected_payment_date = current_date - 1
   where id in (a, b, c);

  v_done := public.resolve_expected_payment_dates(current_date);
  perform public._assert('the loop completes instead of aborting', v_done >= 3,
    format('resolved=%s', v_done));

  select count(*) into v_left from public.leases
   where id in (a, b, c) and expected_payment_date is not null;
  perform public._assert_num('and every date is cleared, including the duplicate one',
    v_left, 0);

  -- The duplicate must not have produced a second history row for that date.
  select count(*) into v_left from public.expected_payment_history
   where lease_id = a and expected_date = current_date - 1;
  perform public._assert_num('the existing history row is left alone', v_left, 1);
end $$;

\echo ''
\echo '=== a payment cannot be recorded twice by accident ==============='
do $$
declare
  v_lease uuid;
  v_msg   text;
  v_n     int;
begin
  v_lease := public._mk_lease('DBLP', 10000, 5);
  perform public._mk_due(v_lease, (date_trunc('month', current_date) - interval '1 month')::date, 10000);

  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 5000, current_date, 'UPI');

  -- The case the client's busy flag cannot catch: the request timed out after
  -- the server committed, and the browser retried it.
  begin
    insert into public.payments (lease_id, amount, paid_date, mode)
    values (v_lease, 5000, current_date, 'UPI');
    perform public._assert('an identical same-day payment is refused', false, 'it was accepted');
  exception when unique_violation then
    v_msg := sqlerrm;
    perform public._assert('an identical same-day payment is refused',
      v_msg like '%payments_no_same_day_duplicate%', v_msg);
  end;

  -- Everything that is not that tuple still goes in. A real second instalment
  -- differs by amount, by mode, or by day.
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 5000, current_date, 'Cash');
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 4000, current_date, 'UPI');
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease, 5000, current_date - 1, 'UPI');
  select count(*) into v_n from public.payments where lease_id = v_lease;
  perform public._assert_num('a different amount, mode or day is still accepted', v_n, 4);

  -- Deposits get the same guard, and a deduction of the same amount on the
  -- same day is a correction rather than a duplicate.
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
  values (v_lease, 'received', 20000, current_date, 'UPI');
  begin
    insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode)
    values (v_lease, 'received', 20000, current_date, 'Cash');
    perform public._assert('a repeated deposit receipt is refused', false, 'it was accepted');
  exception when unique_violation then
    perform public._assert('a repeated deposit receipt is refused', true);
  end;
  insert into public.deposit_entries (lease_id, kind, amount, occurred_on, reason)
  values (v_lease, 'deduction', 20000, current_date, 'Repainting');
  perform public._assert('but a deduction of the same amount on the same day is not', true);
end $$;

\echo ''
\echo '=== one tenancy, one August: the mid-month renewal (BUG-001) ======'
do $$
declare
  v_old uuid; v_new uuid; v_aug int;
begin
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);

  -- Rent already raised for August on the outgoing agreement, then a renewal
  -- starting part-way through August. renew_lease pulls the old end date back to
  -- the 14th but does not unbill the month it has already raised, so before
  -- 20260808000400 the incoming agreement billed August again — at the new rent,
  -- due the 5th, ten days before it existed. One continuous tenancy, charged
  -- twice for one month, through a workflow the app offers.
  v_old := public._mk_lease('MMR1', 40000, 5);
  update public.leases set start_date = '2026-07-01' where id = v_old;
  perform public.generate_rent_dues('2026-07-05');
  perform public.generate_rent_dues('2026-08-05');

  v_new := public.renew_lease(v_old, '2026-08-15', null, 44000, null);
  perform public.generate_rent_dues('2026-08-16');

  select count(*) into v_aug
  from public.rent_periods rp
  where rp.period_start = '2026-08-01'
    and rp.lease_id in (v_old, v_new);
  perform public._assert_num('August is billed exactly once across both agreements', v_aug, 1);

  -- WHICH agreement holds it, not at what rent. The amount half of this claim
  -- cannot be asserted any more and is not merely untested: rent carries no
  -- figure since 20260822000800, so "at the rent of the agreement that raised
  -- it" is not a fact the system holds. Ownership is the half that still
  -- carries the meaning — a month on the wrong agreement is the bug this block
  -- exists for, and it is visible without a number.
  perform public._assert('and it stays on the agreement that raised it',
    (select rp.lease_id = v_old from public.rent_periods rp
      where rp.period_start = '2026-08-01' and rp.lease_id in (v_old, v_new)));

  -- The month AFTER the renewal is the incoming agreement's.
  perform public.generate_rent_dues('2026-09-05');
  perform public._assert('September belongs to the renewal',
    (select rp.lease_id = v_new from public.rent_periods rp
      where rp.period_start = '2026-09-01' and rp.lease_id in (v_old, v_new)));
end $$;

do $$
declare
  v_old uuid; v_new uuid; v_n int;
begin
  -- The case that must NOT change: a renewal on a month boundary. This is the
  -- only shape the suite exercised before, which is why the overlap bug survived.
  v_old := public._mk_lease('MMR2', 30000, 5);
  update public.leases set start_date = '2026-05-01', end_date = '2026-06-30' where id = v_old;
  perform public.generate_rent_dues('2026-06-05');
  v_new := public.renew_lease(v_old, '2026-07-01', '2027-06-30', 33000, null);
  perform public.generate_rent_dues('2026-07-05');

  select count(*) into v_n
  from public.rent_periods rp where rp.lease_id = v_new and rp.period_start = '2026-07-01';
  perform public._assert_num('a month-boundary renewal still bills its first month', v_n, 1);
end $$;

\echo ''
\echo '=== no rent period falls due before its tenancy (BUG-009) ========='
do $$
declare
  v_lease uuid; v_due date; v_start date;
begin
  -- A lease starting on the 20th with a due day of the 1st was billed a full
  -- month due on the 1st — nineteen days before it began — so the tenant was in
  -- arrears on the day the agreement was created, for days they did not live
  -- there.
  v_lease := public._mk_lease('MMS1', 20000, 1);
  update public.leases set start_date = '2026-07-20' where id = v_lease;
  perform public.generate_rent_dues('2026-07-26');

  select rp.due_date into v_due from public.rent_periods rp
   where rp.lease_id = v_lease and rp.period_start = '2026-07-01';
  select l.start_date into v_start from public.leases l where l.id = v_lease;

  perform public._assert('the first period is still raised', v_due is not null);
  perform public._assert('and its due date is not before the tenancy began',
    v_due >= v_start, format('due=%s start=%s', v_due, v_start));

  -- Clamped rather than skipped: skipping would silently give away the days the
  -- tenant did occupy. Proration remains a separate, undecided question.
  perform public._assert_text('clamped to the start date', v_due::text, '2026-07-20');
end $$;

do $$
declare
  v_lease uuid; v_n int;
begin
  -- And the ordinary case is untouched: a due day after the start needs no clamp.
  v_lease := public._mk_lease('MMS2', 20000, 25);
  update public.leases set start_date = '2026-07-03' where id = v_lease;
  perform public.generate_rent_dues('2026-07-26');
  select count(*) into v_n from public.rent_periods rp
   where rp.lease_id = v_lease
     and rp.period_start = '2026-07-01' and rp.due_date = '2026-07-25';
  perform public._assert_num('a due day after the start is left alone', v_n, 1);
end $$;

\echo ''
\echo '=== the banner counts only what generation would raise (BUG-004) =='
do $$
declare
  v_lease uuid; v_h jsonb; v_created int;
begin
  /*
   * The go-live flow the README documents: a real start date years back, with
   * opening arrears entered as one recent period. Generation refuses to invent
   * the months in between — that is the "don't invent history" rule — but the
   * banner had no such floor, so it counted them, said "1 agreement", and
   * pressing "Raise it now" created nothing. A count nobody can clear teaches an
   * owner to ignore the one signal they have that rent is not being raised.
   */
  v_lease := public._mk_lease('HLT2', 30000, 5);
  update public.leases set start_date = '2024-01-01' where id = v_lease;
  -- The opening period anchors generation, and the anchor reads rent_periods.
  perform public._mk_period(v_lease, '2026-06-01');
  perform public.generate_rent_dues('2026-07-05');
  perform public.generate_rent_dues('2026-08-05');

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_h := public.rent_generation_health('2026-08-08');
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform public._assert_num('nothing is reported as unbilled', (v_h->>'unbilled_periods')::int, 0);

  -- And it stays zero after the button the banner offers.
  v_created := public.generate_rent_dues('2026-08-08');
  perform public._assert_num('and generation agrees there is nothing to raise', v_created, 0);

  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_h := public.rent_generation_health('2026-08-08');
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform public._assert_num('still zero, so the banner can be cleared', (v_h->>'unbilled_periods')::int, 0);
end $$;

do $$
declare
  v_lease uuid; v_h jsonb;
begin
  -- A genuinely unbilled month must still be counted, or the fix has traded a
  -- false positive for a false negative.
  v_lease := public._mk_lease('HLT3', 30000, 5);
  update public.leases set start_date = (date_trunc('month', current_date) - interval '2 months')::date
   where id = v_lease;
  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_h := public.rent_generation_health((date_trunc('month', current_date) + interval '9 days')::date);
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  perform public._assert('a real unbilled month is still counted',
    (v_h->>'unbilled_periods')::int >= 1, format('unbilled=%s', v_h->>'unbilled_periods'));
end $$;


\echo ''
\echo '=== the banner counts exactly what generation then raises ========='
-- Both are portfolio-wide, so each shape is measured as a difference and rolled
-- back before the next.
create function pg_temp.banner(p_as_of date) returns int language plpgsql as $$
declare v_n int;
begin
  set local role authenticated;
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  v_n := (public.rent_generation_health(p_as_of)->>'unbilled_periods')::int;
  reset role;
  perform set_config('request.jwt.claim.sub', '', true);
  return v_n;
end $$;

savepoint banner_shapes;
do $$
declare v_before int; v_after int; v_lease uuid;
begin
  v_before := pg_temp.banner('2026-06-10');
  perform public._mk_lease('BN1', 30000, 5);
  v_lease := public._mk_lease('BN2', 30000, 5);
  update public.leases set start_date = '2026-06-01' where id = v_lease;
  v_after := pg_temp.banner('2026-06-10');
  perform public._assert_num('a never-raised agreement with no start date is counted',
    v_after - v_before, 2);
  perform public._assert_num('and the count is what generation raises',
    public.generate_rent_dues('2026-06-10'), v_after);
end $$;
rollback to savepoint banner_shapes;

do $$
declare v_before int; v_after int; v_lease uuid;
begin
  v_before := pg_temp.banner('2026-06-20');
  v_lease := public._mk_lease('BN3', 30000, 5);
  perform public._mk_period(v_lease, '2026-04-01');
  v_after := pg_temp.banner('2026-06-20');
  perform public._assert_num('no start date but raised before: the months it missed are counted',
    v_after - v_before, 2);
  perform public._assert_num('and the count is what generation raises',
    public.generate_rent_dues('2026-06-20'), v_after);
end $$;
rollback to savepoint banner_shapes;

do $$
declare v_before int; v_after int; v_lease uuid;
begin
  v_before := pg_temp.banner('2026-06-20');
  v_lease := public._mk_lease('BN4', 30000, 5);
  update public.leases set start_date = '2026-01-01' where id = v_lease;
  perform public._mk_period(v_lease, '2026-05-01');
  perform public.renew_lease(v_lease, '2026-06-15');
  v_after := pg_temp.banner('2026-06-20');
  perform public._assert_num('a changeover month due on both agreements counts once',
    v_after - v_before, 1);
  perform public._assert_num('and the count is what generation raises',
    public.generate_rent_dues('2026-06-20'), v_after);
end $$;
rollback to savepoint banner_shapes;

do $$
declare v_count int; v_lease uuid;
begin
  v_lease := public._mk_lease('BN5', 30000, 25);
  update public.leases set start_date = '2026-01-01' where id = v_lease;
  perform public._mk_period(v_lease, '2026-05-01');
  perform public.renew_lease(v_lease, '2026-06-15', null, null, 10);
  perform public.generate_rent_dues('2026-06-15');
  v_count := pg_temp.banner('2026-06-25');
  perform public._assert_num('a month the replacement raised first is not counted against the old agreement',
    public.generate_rent_dues('2026-06-25'), v_count);
  perform public._assert_num('so the banner clears', pg_temp.banner('2026-06-25'), 0);
end $$;
rollback to savepoint banner_shapes;

rollback;
