-- =============================================================================
-- 08_regression_test.sql
-- The third audit's findings — four of which the SECOND audit's fixes created.
--
-- That is the reason this file exists in the shape it does. 07_hardening_test
-- asserts that each fix works on the case it was written for. It does not ask
-- what ELSE now runs through the code path that fix touched, and that is where
-- every regression below came from: raise_charge_for_month is called from three
-- places and only one was in front of me.
--
-- So each block here exercises the ROUTINE path as well as the special one.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

insert into auth.users (id, email) values ('11111111-1111-1111-1111-111111111111', 'o@example.test');
insert into public.profiles (id, role, name) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin', 'Owner');
insert into public.properties (id, name, type, address) values
  ('a2000000-0000-0000-0000-0000000000d1', 'Block', 'commercial', 'MG Road, Pune');
insert into public.units (id, property_id, label) values
  ('b2000000-0000-0000-0000-0000000000d1', 'a2000000-0000-0000-0000-0000000000d1', 'Shop 1'),
  ('b2000000-0000-0000-0000-0000000000d2', 'a2000000-0000-0000-0000-0000000000d1', 'Shop 2'),
  ('b2000000-0000-0000-0000-0000000000d3', 'a2000000-0000-0000-0000-0000000000d1', 'Shop 3'),
  ('b2000000-0000-0000-0000-0000000000d4', 'a2000000-0000-0000-0000-0000000000d1', 'Shop 4');
insert into public.tenants (id, name, phone) values
  ('c2000000-0000-0000-0000-0000000000d1', 'T1', '+919990002001'),
  ('c2000000-0000-0000-0000-0000000000d2', 'T2', '+919990002002'),
  ('c2000000-0000-0000-0000-0000000000d3', 'T3', '+919990002003'),
  ('c2000000-0000-0000-0000-0000000000d4', 'T4', '+919990002004');
insert into public.leases (id, unit_id, tenant_id, due_day, start_date, end_date, status)
values
  ('d2000000-0000-0000-0000-0000000000d1', 'b2000000-0000-0000-0000-0000000000d1',
   'c2000000-0000-0000-0000-0000000000d1', 5, '2025-10-01', '2027-12-31', 'active'),
  ('d2000000-0000-0000-0000-0000000000d2', 'b2000000-0000-0000-0000-0000000000d2',
   'c2000000-0000-0000-0000-0000000000d2', 5, '2025-10-01',
   (date_trunc('month', (now() at time zone 'Asia/Kolkata')::date) + interval '2 months' - interval '1 day')::date,
   'active'),
  ('d2000000-0000-0000-0000-0000000000d3', 'b2000000-0000-0000-0000-0000000000d3',
   'c2000000-0000-0000-0000-0000000000d3', 5, '2025-10-01', '2027-12-31', 'active'),
  -- Its own lease, because this block ends it and the renewal block below still
  -- needs an agreement it can renew.
  ('d2000000-0000-0000-0000-0000000000d4', 'b2000000-0000-0000-0000-0000000000d4',
   'c2000000-0000-0000-0000-0000000000d4', 5, '2025-10-01', '2027-12-31', 'active');


\echo ''
\echo '=== a billed month keeps the amount it was billed with ==========='
-- ASSUMPTIONS 3.15: months already raised keep what they were raised with, the
-- same rule rent follows. 20260808000500 broke this by giving the routine
-- current-month path a DO UPDATE that was written for a different case.
do $$
declare v_charge uuid; v_first numeric; v_after numeric; v_month date;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  perform public.generate_rent_dues();

  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('d2000000-0000-0000-0000-0000000000d1', 'CAM', 3000, v_month)
  returning id into v_charge;

  select amount into v_first from public.rent_dues
   where lease_id = 'd2000000-0000-0000-0000-0000000000d1'
     and kind = 'charge' and period_start = v_month;
  perform public._assert_num('the charge is raised at its original amount', v_first, 3000);

  -- The owner amends the rule, expecting it to bite from next month.
  update public.lease_charges set amount = 4000 where id = v_charge;
  perform public.generate_rent_dues();

  select amount into v_after from public.rent_dues
   where lease_id = 'd2000000-0000-0000-0000-0000000000d1'
     and kind = 'charge' and period_start = v_month;
  perform public._assert_num('and tonight''s run does not re-price it', v_after, 3000);

  perform public._assert_num('still exactly one charge line for the month',
    (select count(*) from public.rent_dues
      where lease_id = 'd2000000-0000-0000-0000-0000000000d1'
        and kind = 'charge' and period_start = v_month), 1);
end $$;


\echo ''
\echo '=== renaming a charge does not stop rent for the whole portfolio ='
-- generate_rent_dues is one transaction. A 23505 anywhere in it rolls back the
-- ENTIRE nightly pass, every property, and does so again every night. The stale
-- rent_dues_charge_uk that 20260808000500 forgot to drop made a rename do that.
do $$
declare v_charge uuid; v_n int; v_month date;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('d2000000-0000-0000-0000-0000000000d3', 'CAM', 1000, v_month)
  returning id into v_charge;

  update public.lease_charges set name = 'Common Area Maintenance' where id = v_charge;

  v_n := public.generate_rent_dues();
  perform public._assert('the nightly run still completes after a rename', v_n is not null);

  perform public._assert_num('and the renamed charge did not duplicate the month',
    (select count(*) from public.rent_dues
      where lease_id = 'd2000000-0000-0000-0000-0000000000d3'
        and kind = 'charge' and period_start = v_month), 1);
end $$;


\echo ''
\echo '=== a one-off charge is never touched by a recurring rule ======='
-- The block here used to assert that re-adding a rule ADOPTS the orphaned line.
-- 20260808000700 removed that adoption: it could not distinguish an orphan from
-- a one-off charge, so it re-priced a ₹25,000 one-off down to the recurring
-- rule's ₹2,000 and skipped raising the recurring line at all. That is the case
-- asserted now, because it is the one that loses money.
do $$
declare v_month date; v_oneoff numeric; v_rule numeric;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  perform public.generate_rent_dues();

  -- A lift repair recovered from the tenant, entered by hand, sharing a name
  -- with a recurring rule that has not been raised for this month yet.
  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
  values ('d2000000-0000-0000-0000-0000000000d3', v_month,
          (v_month + interval '1 month' - interval '1 day')::date,
          (v_month + 4), 25000, 'charge', 'Maintenance');

  insert into public.lease_charges (lease_id, name, amount, start_month)
  values ('d2000000-0000-0000-0000-0000000000d3', 'Maintenance', 2000, v_month);

  perform public.generate_rent_dues();

  select amount into v_oneoff from public.rent_dues
   where lease_id = 'd2000000-0000-0000-0000-0000000000d3'
     and kind = 'charge' and period_start = v_month
     and label = 'Maintenance' and lease_charge_id is null;
  perform public._assert_num('the hand-entered charge keeps its amount', v_oneoff, 25000);

  -- Filtered by label as well: this lease also carries the renamed
  -- "Common Area Maintenance" rule line from the block above.
  select amount into v_rule from public.rent_dues
   where lease_id = 'd2000000-0000-0000-0000-0000000000d3'
     and kind = 'charge' and period_start = v_month
     and label = 'Maintenance' and lease_charge_id is not null;
  perform public._assert_num('and the recurring rule still raises its own line', v_rule, 2000);

  -- Scoped to the label under test: this lease already carries a renamed
  -- "Common Area Maintenance" line from the rename block above, and counting
  -- every charge on the lease would fold it in and assert the wrong thing.
  perform public._assert_num('two lines, neither swallowing the other',
    (select count(*) from public.rent_dues
      where lease_id = 'd2000000-0000-0000-0000-0000000000d3'
        and kind = 'charge' and period_start = v_month
        and label = 'Maintenance'), 2);
end $$;


\echo ''
\echo '=== a tenant who moved out is not billed after leaving =========='
-- 20260808000600 widened the generation cursor to every agreement ended this
-- month, which billed movers-out, terminated agreements, and both tenancies on
-- a re-let unit — ₹113,000 on one unit for one month. 700 narrows it to the one
-- case it was ever about: an agreement ended BECAUSE it was renewed.
do $$
declare v_month date; v_due date; v_n int;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  v_due   := (v_month + 4);

  -- Moved out on the 2nd, before the due day. renewal_status untouched.
  update public.leases
     set status = 'ended', end_date = (v_month + 1)
   where id = 'd2000000-0000-0000-0000-0000000000d4';

  -- Both statements read rent_periods. Generation has written there since
  -- 20260822000500, so clearing rent_dues would leave the reminder standing and
  -- counting rent_dues would report 0 however generation behaved.
  delete from public.rent_periods where lease_id = 'd2000000-0000-0000-0000-0000000000d4'
    and period_start = v_month;

  perform public.generate_rent_dues((v_due + 5)::date);

  select count(*) into v_n from public.rent_periods
   where lease_id = 'd2000000-0000-0000-0000-0000000000d4' and period_start = v_month;
  perform public._assert_num('no rent is raised against a tenant who has left', v_n, 0);

  -- And the banner must agree, or it reports a month generation will never raise.
  perform public._assert('the owner banner does not count it either',
    coalesce((public.rent_generation_health((v_due + 5)::date) ->> 'unbilled_periods')::int, 0) = 0);
end $$;


\echo ''
\echo '=== an agreement whose term still runs is still billed ==========='
-- renew_lease flips the outgoing agreement to 'ended' immediately while keeping
-- its end_date, and generation filtered on status. Between the renewal and the
-- new term's start, nobody billed the months in between — on the workflow the
-- app itself nags people into, silently, with no way to recover in the app.
do $$
declare v_new uuid; v_next date; v_rows int;
begin
  v_next := (date_trunc('month', (now() at time zone 'Asia/Kolkata')::date) + interval '1 month')::date;

  perform public.generate_rent_dues();

  -- Renew now, starting the day after the old term ends — which is what the
  -- renew form pre-fills, and the old term still has two months to run.
  v_new := public.renew_lease(
    'd2000000-0000-0000-0000-0000000000d2'::uuid,
    ((select end_date from public.leases where id = 'd2000000-0000-0000-0000-0000000000d2') + 1)::date,
    null, 55000::numeric);

  perform public._assert_text('the outgoing agreement is marked ended immediately',
    (select status::text from public.leases where id = 'd2000000-0000-0000-0000-0000000000d2'), 'ended');

  -- Next month's run, still inside the old term. Dated the 10th, not the 1st:
  -- generation refuses a month before its due day (due_day is 5 here), so
  -- asking on the 1st correctly creates nothing and would have proved nothing.
  perform public.generate_rent_dues((v_next + 9)::date);

  select count(*) into v_rows from public.rent_periods
   where period_start = v_next
     and lease_id in ('d2000000-0000-0000-0000-0000000000d2', v_new);
  perform public._assert_num('a month inside the old term is billed exactly once', v_rows, 1);

  perform public._assert('and it is billed on the agreement that covers it',
    (select lease_id = 'd2000000-0000-0000-0000-0000000000d2' from public.rent_periods
      where period_start = v_next
        and lease_id in ('d2000000-0000-0000-0000-0000000000d2', v_new)));
end $$;


\echo ''
\echo '=== two renewals in one month do not re-bill it ================='
-- The predecessor floor walked one hop. Renew twice inside a month and the
-- middle agreement has no rent rows at all: max() over nothing is NULL,
-- greatest() drops it, and the floor disappears.
do $$
declare v_b uuid; v_c uuid; v_month date; v_rows int;
begin
  v_month := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  perform public.generate_rent_dues();

  perform public._assert_num('this month is billed once on the original agreement',
    (select count(*) from public.rent_periods
      where lease_id = 'd2000000-0000-0000-0000-0000000000d1'
        and period_start = v_month), 1);

  v_b := public.renew_lease('d2000000-0000-0000-0000-0000000000d1'::uuid,
                            (v_month + 14)::date, null, 54000::numeric);
  v_c := public.renew_lease(v_b, (v_month + 20)::date, null, 56000::numeric);

  perform public._assert_num('the middle agreement was never billed',
    (select count(*) from public.rent_periods where lease_id = v_b), 0);

  perform public._assert('the floor survives an unbilled agreement in the chain',
    public.lease_predecessor_floor(v_c) is not null);

  perform public.generate_rent_dues();

  select count(*) into v_rows from public.rent_periods
   where period_start = v_month
     and lease_id in ('d2000000-0000-0000-0000-0000000000d1', v_b, v_c);
  perform public._assert_num('and the month is still billed exactly once', v_rows, 1);
end $$;


\echo ''
\echo '=== a changeover month is raised once, however the runs fall ======'
do $$
declare
  v_old uuid; v_new uuid; c record;
begin
  for c in select * from (values
      ('one run reaches both due days',      20, null::int, '2026-06-20'::date, null::date, 'old'),
      ('a catch-up run after missed nights',  5, null,      '2026-06-20',       null,       'old'),
      ('the replacement falls due first',    25, 10,        '2026-06-15',       '2026-06-25', 'new')
    ) as t(label, due_day, new_due_day, run_1, run_2, owner)
  loop
    v_old := public._mk_lease('CO ' || c.due_day, 50000, c.due_day);
    update public.leases set start_date = '2026-01-01' where id = v_old;
    insert into public.lease_charges (lease_id, name, category, amount, start_month)
    values (v_old, 'CAM', 'cam', 2000, '2026-01-01');
    perform public._mk_period(v_old, '2026-05-01');
    v_new := public.renew_lease(v_old, '2026-06-15', null, null, c.new_due_day);

    perform public.generate_rent_dues(c.run_1);
    if c.run_2 is not null then
      perform public.generate_rent_dues(c.run_2);
    end if;

    perform public._assert_num(c.label || ': June has one reminder across the chain',
      (select count(*) from public.rent_periods
        where lease_id in (v_old, v_new) and period_start = '2026-06-01'), 1);
    perform public._assert(c.label || ': on the ' || c.owner || ' agreement',
      exists (select 1 from public.rent_periods
               where lease_id = case c.owner when 'old' then v_old else v_new end
                 and period_start = '2026-06-01'));
    perform public._assert_num(c.label || ': and June CAM is raised once',
      (select coalesce(sum(amount), 0) from public.rent_dues
        where lease_id in (v_old, v_new) and period_start = '2026-06-01' and label = 'CAM'), 2000);
  end loop;
end $$;


\echo ''
\echo '=== "today" is the Indian calendar day in bodies too ============'
do $$
begin
  perform public._assert_num('no function reads current_date anywhere',
    (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'public' and p.prokind = 'f'
        and pg_get_functiondef(p.oid) ilike '%current_date%'), 0);
end $$;


\echo ''
\echo '=== one charge index, and it is the right one ==================='
do $$
begin
  -- Two live unique indexes that disagree is what made a rename fatal.
  perform public._assert_num('exactly one unique charge index on rent_dues',
    (select count(*) from pg_indexes
      where tablename = 'rent_dues' and indexdef like 'CREATE UNIQUE%'
        and (indexname like '%charge%')), 1);
end $$;


\echo ''
\echo '=== renewal_status cannot be set by hand ========================'
set local role authenticated;
do $$ begin perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true); end $$;
-- As the owner this is allowed; the manager case is what the guard is for, and
-- 07_hardening covers manager refusals. Here we only assert the owner is not
-- blocked, so the guard cannot have been written too broadly.
do $$
declare v_n int;
begin
  update public.leases set renewal_status = 'renewed'
   where id = 'd2000000-0000-0000-0000-0000000000d3';
  get diagnostics v_n = row_count;
  perform public._assert_num('control: an owner may still correct renewal_status', v_n, 1);
end $$;
reset role;


\echo ''
\echo '=== an expected payment date cannot be years out ================'
do $$
begin
  perform public._assert_denied(
    'a mistyped year is refused',
    $sql$update public.leases set expected_payment_date =
           ((now() at time zone 'Asia/Kolkata')::date + interval '4 years')::date
          where id = 'd2000000-0000-0000-0000-0000000000d1'$sql$);
end $$;

do $$
declare v_n int;
begin
  update public.leases
     set expected_payment_date = ((now() at time zone 'Asia/Kolkata')::date + 30)
   where id = 'd2000000-0000-0000-0000-0000000000d1';
  get diagnostics v_n = row_count;
  perform public._assert_num('control: a date next month still saves', v_n, 1);
end $$;

rollback;
