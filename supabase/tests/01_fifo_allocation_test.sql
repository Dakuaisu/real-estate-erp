-- =============================================================================
-- 01_fifo_allocation_test.sql
-- Tests for get_lease_balance() / get_follow_up_today() / generate_rent_dues()
-- / resolve_expected_payment_dates() — Build Spec Sections 6, 7.3, 7.4.
--
-- Required cases from Section 6 are covered by CASE 1-4 below:
--   CASE 1  a single unpaid period
--   CASE 2  a partially paid period
--   CASE 3  a payment that spans multiple outstanding periods
--   CASE 4  an overpayment producing a credit (and that credit auto-netting
--           against the next generated rent_due, with nothing to reconcile)
--
-- Run with: psql -v ON_ERROR_STOP=1 -f this_file
-- Everything runs inside a transaction that is rolled back at the end.
-- =============================================================================

begin;

set local timezone to 'Asia/Kolkata';

-- A fixed "today" so the suite is deterministic regardless of the wall clock.
create temporary table t_ref (as_of date) on commit drop;
insert into t_ref values ('2026-07-30');

\echo ''
\echo '=== CASE 1: a single unpaid period ==============================='
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  v_as_of date := (select as_of from t_ref);
begin
  v_lease := public._mk_lease('C1', 50000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 50000);

  v_bal := public.get_lease_balance(v_lease, v_as_of);

  perform public._assert_num ('C1 total_due',                  (v_bal->>'total_due')::numeric,         50000);
  perform public._assert_num ('C1 total_paid',                 (v_bal->>'total_paid')::numeric,        0);
  perform public._assert_num ('C1 total_outstanding',          (v_bal->>'total_outstanding')::numeric, 50000);
  perform public._assert_num ('C1 credit',                     (v_bal->>'credit')::numeric,            0);
  perform public._assert_num ('C1 one period in breakdown',    jsonb_array_length(v_bal->'periods'),   1);
  perform public._assert_text('C1 period status',              v_bal->'periods'->0->>'status',         'unpaid');
  perform public._assert_num ('C1 period covered',             (v_bal->'periods'->0->>'covered')::numeric,     0);
  perform public._assert_num ('C1 period outstanding',         (v_bal->'periods'->0->>'outstanding')::numeric, 50000);
  perform public._assert_text('C1 period flagged overdue',     v_bal->'periods'->0->>'overdue',        'true');
  perform public._assert_text('C1 oldest unpaid due date',     v_bal->>'oldest_unpaid_due_date',       '2026-06-05');
end $$;


\echo ''
\echo '=== CASE 2: a partially paid period =============================='
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  v_as_of date := (select as_of from t_ref);
begin
  v_lease := public._mk_lease('C2', 50000, 5);
  perform public._mk_due(v_lease, '2026-06-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 20000, '2026-06-10', 'UPI');

  v_bal := public.get_lease_balance(v_lease, v_as_of);

  perform public._assert_num ('C2 total_paid',         (v_bal->>'total_paid')::numeric,        20000);
  perform public._assert_num ('C2 total_outstanding',  (v_bal->>'total_outstanding')::numeric, 30000);
  perform public._assert_num ('C2 credit',             (v_bal->>'credit')::numeric,            0);
  perform public._assert_text('C2 period status',      v_bal->'periods'->0->>'status',         'partially_paid');
  perform public._assert_num ('C2 period covered',     (v_bal->'periods'->0->>'covered')::numeric,     20000);
  perform public._assert_num ('C2 period outstanding', (v_bal->'periods'->0->>'outstanding')::numeric, 30000);
end $$;


\echo ''
\echo '=== CASE 3: one payment spanning multiple outstanding periods ===='
do $$
declare
  v_lease  uuid;
  v_lease2 uuid;
  v_bal    jsonb;
  v_bal2   jsonb;
  v_as_of  date := (select as_of from t_ref);
begin
  -- Three periods of 50,000 = 150,000 due. One payment of 120,000.
  -- FIFO: May fully covered, June fully covered, July partly (30,000 left).
  v_lease := public._mk_lease('C3', 50000, 5);
  perform public._mk_due(v_lease, '2026-05-01', 50000);
  perform public._mk_due(v_lease, '2026-06-01', 50000);
  perform public._mk_due(v_lease, '2026-07-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 120000, '2026-07-20', 'Bank transfer');

  v_bal := public.get_lease_balance(v_lease, v_as_of);

  perform public._assert_num ('C3 total_due',                 (v_bal->>'total_due')::numeric,         150000);
  perform public._assert_num ('C3 total_outstanding',         (v_bal->>'total_outstanding')::numeric, 30000);
  perform public._assert_num ('C3 credit',                    (v_bal->>'credit')::numeric,            0);
  perform public._assert_num ('C3 three periods',             jsonb_array_length(v_bal->'periods'),   3);

  perform public._assert_text('C3 May status',                v_bal->'periods'->0->>'status',         'paid');
  perform public._assert_num ('C3 May covered',               (v_bal->'periods'->0->>'covered')::numeric,     50000);
  perform public._assert_text('C3 June status',               v_bal->'periods'->1->>'status',         'paid');
  perform public._assert_num ('C3 June covered',              (v_bal->'periods'->1->>'covered')::numeric,     50000);
  perform public._assert_text('C3 July status',               v_bal->'periods'->2->>'status',         'partially_paid');
  perform public._assert_num ('C3 July covered',              (v_bal->'periods'->2->>'covered')::numeric,     20000);
  perform public._assert_num ('C3 July outstanding',          (v_bal->'periods'->2->>'outstanding')::numeric, 30000);
  perform public._assert_text('C3 oldest unpaid is July',     v_bal->>'oldest_unpaid_due_date',       '2026-07-05');

  -- Same money arriving as two separate payments must allocate identically:
  -- the pool is a sum, so payment order cannot change the outcome.
  v_lease2 := public._mk_lease('C3b', 50000, 5);
  perform public._mk_due(v_lease2, '2026-05-01', 50000);
  perform public._mk_due(v_lease2, '2026-06-01', 50000);
  perform public._mk_due(v_lease2, '2026-07-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease2, 60000, '2026-07-02', 'Cash');
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_lease2, 60000, '2026-07-20', 'UPI');

  v_bal2 := public.get_lease_balance(v_lease2, v_as_of);
  perform public._assert_text('C3 split payments allocate the same',
    public._alloc_shape(v_bal2), public._alloc_shape(v_bal));
end $$;


\echo ''
\echo '=== CASE 4: overpayment produces a credit, which auto-nets ======='
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  v_as_of date := (select as_of from t_ref);
begin
  -- Two periods of 50,000 = 100,000 due. Tenant pays 130,000.
  v_lease := public._mk_lease('C4', 50000, 5);
  perform public._mk_due(v_lease, '2026-05-01', 50000);
  perform public._mk_due(v_lease, '2026-06-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 130000, '2026-06-05', 'Bank transfer');

  v_bal := public.get_lease_balance(v_lease, v_as_of);

  perform public._assert_num ('C4 total_outstanding is zero', (v_bal->>'total_outstanding')::numeric, 0);
  perform public._assert_num ('C4 credit held',               (v_bal->>'credit')::numeric,            30000);
  perform public._assert_text('C4 May paid',                  v_bal->'periods'->0->>'status',         'paid');
  perform public._assert_text('C4 June paid',                 v_bal->'periods'->1->>'status',         'paid');
  perform public._assert_text('C4 nothing unpaid',            v_bal->>'oldest_unpaid_due_date',       '<null>');

  -- Now the next period is generated. The 30,000 credit must be consumed
  -- automatically, with no reconciliation step anywhere.
  perform public._mk_due(v_lease, '2026-07-01', 50000);
  v_bal := public.get_lease_balance(v_lease, v_as_of);

  perform public._assert_num ('C4 credit absorbed by next period',
                              (v_bal->>'total_outstanding')::numeric, 20000);
  perform public._assert_num ('C4 credit now exhausted',      (v_bal->>'credit')::numeric,            0);
  perform public._assert_text('C4 July partially covered by credit',
                              v_bal->'periods'->2->>'status', 'partially_paid');
  perform public._assert_num ('C4 July covered from credit',
                              (v_bal->'periods'->2->>'covered')::numeric, 30000);

  -- And an overpayment larger than everything ever due stays a pure credit.
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 70000, '2026-07-06', 'UPI');
  v_bal := public.get_lease_balance(v_lease, v_as_of);
  perform public._assert_num ('C4 fully paid after top-up',   (v_bal->>'total_outstanding')::numeric, 0);
  perform public._assert_num ('C4 residual credit carried',   (v_bal->>'credit')::numeric,            50000);
end $$;


\echo ''
\echo '=== CASE 5: edge cases =========================================='
do $$
declare
  v_lease uuid;
  v_bal   jsonb;
  v_as_of date := (select as_of from t_ref);
begin
  -- A lease with no periods at all.
  v_lease := public._mk_lease('C5a', 50000, 5);
  v_bal   := public.get_lease_balance(v_lease, v_as_of);
  perform public._assert_num ('C5 no periods -> zero outstanding', (v_bal->>'total_outstanding')::numeric, 0);
  perform public._assert_num ('C5 no periods -> empty breakdown',  jsonb_array_length(v_bal->'periods'),   0);

  -- Payment on a lease with no periods yet is entirely a credit (advance rent).
  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 50000, '2026-07-01', 'Cash');
  v_bal := public.get_lease_balance(v_lease, v_as_of);
  perform public._assert_num ('C5 advance rent held as credit',    (v_bal->>'credit')::numeric,            50000);

  -- A future period is outstanding but NOT overdue.
  v_lease := public._mk_lease('C5b', 50000, 5);
  perform public._mk_due(v_lease, '2026-09-01', 50000);
  v_bal := public.get_lease_balance(v_lease, v_as_of);
  perform public._assert_num ('C5 future period outstanding',      (v_bal->>'total_outstanding')::numeric, 50000);
  perform public._assert_text('C5 future period not overdue',      v_bal->'periods'->0->>'overdue',        'false');

  -- Unknown lease id returns null rather than a zeroed-out object.
  perform public._assert('C5 unknown lease returns null',
                         public.get_lease_balance('00000000-0000-0000-0000-000000000000', v_as_of) is null);
end $$;


\echo ''
\echo '=== CASE 6: a later edit never rewrites a raised reminder ========'
do $$
declare
  v_lease uuid;
  v_n     int;
begin
  /*
   * This case used to prove that a rent escalation did not re-price a month
   * already generated. Rent left the schema in 20260822000800 — the system
   * records THAT a month is owed and never what it is worth — so there is no
   * amount left to re-price.
   *
   * The invariant underneath it survives intact and still needs guarding: a
   * month, once raised, is history and nothing edited afterwards may rewrite it.
   * due_day is the column that would do the damage now, because it decides the
   * due date every reminder is stamped with, and the follow-up list sorts and
   * ages the whole portfolio by exactly that date.
   */
  v_lease := public._mk_lease('C6', 50000, 10);

  -- June raised while rent was due on the 10th.
  perform public.generate_rent_dues('2026-06-10');
  -- The agreement moves to the 20th.
  update public.leases set due_day = 20 where id = v_lease;
  -- July raised under the new day.
  perform public.generate_rent_dues('2026-07-20');

  perform public._assert_num('C6 June keeps the due date it was raised with',
    (select count(*) from public.rent_periods rp
     where rp.lease_id = v_lease
       and rp.period_start = '2026-06-01'
       and rp.due_date = '2026-06-10'), 1);

  perform public._assert_num('C6 July takes the new one',
    (select count(*) from public.rent_periods rp
     where rp.lease_id = v_lease
       and rp.period_start = '2026-07-01'
       and rp.due_date = '2026-07-20'), 1);

  select count(*) into v_n from public.rent_periods where lease_id = v_lease;
  perform public._assert_num('C6 and exactly two months are on the books', v_n, 2);
end $$;


\echo ''
\echo '=== CASE 7: generate_rent_dues — clamping and idempotency ========'
do $$
declare
  v_lease uuid;
  v_n1    int;
  v_n2    int;
  v_due   date;
begin
  -- due_day 31 in February must clamp to the last day of the month.
  v_lease := public._mk_lease('C7', 40000, 31);
  v_n1 := public.generate_rent_dues('2026-02-28');
  perform public._assert('C7 generated on clamped due day', v_n1 >= 1, format('created=%s', v_n1));

  select rp.due_date into v_due
  from public.rent_periods rp where rp.lease_id = v_lease;
  perform public._assert_text('C7 Feb due date clamped to 28th', v_due::text, '2026-02-28');

  -- Re-running the same day creates nothing (unique constraint + do nothing).
  v_n2 := public.generate_rent_dues('2026-02-28');
  perform public._assert_num('C7 re-run is a no-op', v_n2, 0);

  -- Nothing is generated on a day that is not the lease's due day.
  -- Reads rent_periods, like the assertion below it. Against rent_dues this
  -- expects 0 and gets 0 whatever generation does, because generation has not
  -- written there since 20260822000500 — a guard that cannot fail guards
  -- nothing.
  --
  -- And it RUNS on a non-due day, which it did not before: March is inside the
  -- look-back window and its clamped due date is the 31st, so only the
  -- `v_due > p_as_of` gate holds this at zero. Without the run the assertion was
  -- counting a month nothing had yet been asked to raise.
  perform public.generate_rent_dues('2026-03-15');
  perform public._assert_num('C7 no generation on a non-due day',
    (select count(*) from public.rent_periods rp where rp.lease_id = v_lease and rp.period_start = '2026-03-01'), 0);
  perform public.generate_rent_dues('2026-03-31');
  perform public._assert_num('C7 generated in March on the 31st',
    (select count(*) from public.rent_periods rp where rp.lease_id = v_lease and rp.period_start = '2026-03-01'), 1);

  -- Ended leases are skipped.
  update public.leases set status = 'ended' where id = v_lease;
  perform public.generate_rent_dues('2026-04-30');
  perform public._assert_num('C7 ended lease not generated',
    (select count(*) from public.rent_periods rp where rp.lease_id = v_lease and rp.period_start = '2026-04-01'), 0);
end $$;


\echo ''
\echo '=== CASE 8: "Follow up today" inclusion, ordering, consistency ==='
do $$
declare
  v_as_of date := (select as_of from t_ref);
  v_a uuid; v_b uuid; v_c uuid; v_d uuid; v_e uuid; v_f uuid;
  v_row record;
  v_rank int;
begin
  -- Isolate this case: only these six leases should exist for the assertions.
  delete from public.payments;
  delete from public.rent_dues;
  delete from public.expected_payment_history;
  delete from public.leases;

  -- A: overdue, no expected date on file  -> INCLUDED (plain overdue)
  v_a := public._mk_lease('FA', 50000, 5);
  perform public._mk_due(v_a, '2026-06-01', 50000);

  -- B: outstanding, expected date is TODAY -> INCLUDED
  v_b := public._mk_lease('FB', 50000, 5);
  perform public._mk_due(v_b, '2026-07-01', 50000);
  update public.leases set expected_payment_date = v_as_of where id = v_b;

  -- C: outstanding, expected date has PASSED -> INCLUDED, most urgent
  v_c := public._mk_lease('FC', 50000, 5);
  perform public._mk_due(v_c, '2026-07-01', 50000);
  update public.leases set expected_payment_date = v_as_of - 9 where id = v_c;

  -- D: outstanding, expected date in the FUTURE -> EXCLUDED
  v_d := public._mk_lease('FD', 50000, 5);
  perform public._mk_due(v_d, '2026-06-01', 50000);
  update public.leases set expected_payment_date = v_as_of + 3 where id = v_d;

  -- E: overdue period but fully paid -> EXCLUDED
  v_e := public._mk_lease('FE', 50000, 5);
  perform public._mk_due(v_e, '2026-06-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_e, 50000, '2026-06-05', 'UPI');

  -- F: outstanding but the period is not due yet -> EXCLUDED
  v_f := public._mk_lease('FF', 50000, 5);
  perform public._mk_due(v_f, '2026-09-01', 50000);

  perform public._assert_num('F8 exactly three rows to follow up',
    (select count(*) from public.get_follow_up_today(v_as_of)), 3);

  perform public._assert('F8 A included (plain overdue)',
    exists (select 1 from public.get_follow_up_today(v_as_of) f
            where f.lease_id = v_a and f.reason = 'overdue_no_expected_date'));
  perform public._assert('F8 B included (expected date today)',
    exists (select 1 from public.get_follow_up_today(v_as_of) f
            where f.lease_id = v_b and f.reason = 'expected_date_today'));
  perform public._assert('F8 C included (expected date missed)',
    exists (select 1 from public.get_follow_up_today(v_as_of) f
            where f.lease_id = v_c and f.reason = 'expected_date_missed'));
  perform public._assert('F8 D excluded (expected date still in future)',
    not exists (select 1 from public.get_follow_up_today(v_as_of) f where f.lease_id = v_d));
  perform public._assert('F8 E excluded (nothing outstanding)',
    not exists (select 1 from public.get_follow_up_today(v_as_of) f where f.lease_id = v_e));
  perform public._assert('F8 F excluded (not due yet)',
    not exists (select 1 from public.get_follow_up_today(v_as_of) f where f.lease_id = v_f));

  -- Ordering: oldest overdue / earliest missed date first.
  -- C expected 2026-07-21, A overdue since 2026-06-05, B expected today.
  select f.lease_id into v_row from public.get_follow_up_today(v_as_of) f limit 1;
  perform public._assert('F8 most urgent row is A (overdue since June)',
    (select f.lease_id from public.get_follow_up_today(v_as_of) f
     order by f.urgency_date limit 1) = v_a);

  select count(*) into v_rank from public.get_follow_up_today(v_as_of) f
    where f.lease_id = v_b and f.days_late = 0;
  perform public._assert_num('F8 B is 0 days late', v_rank, 1);

  select count(*) into v_rank from public.get_follow_up_today(v_as_of) f
    where f.lease_id = v_c and f.days_late = 9;
  perform public._assert_num('F8 C is 9 days late', v_rank, 1);

  -- The list total must agree with the FIFO function for every row, since the
  -- list computes it set-based rather than by calling the function per lease.
  for v_row in select * from public.get_follow_up_today(v_as_of) loop
    perform public._assert_num(
      format('F8 list total agrees with get_lease_balance for %s', v_row.tenant_name),
      v_row.total_outstanding,
      (public.get_lease_balance(v_row.lease_id, v_as_of)->>'total_outstanding')::numeric);
    perform public._assert_text(
      format('F8 list oldest-unpaid agrees with get_lease_balance for %s', v_row.tenant_name),
      v_row.oldest_unpaid_due_date::text,
      public.get_lease_balance(v_row.lease_id, v_as_of)->>'oldest_unpaid_due_date');
  end loop;

  -- A partially paid overdue lease still shows the remaining balance only.
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_a, 20000, v_as_of, 'Cash');
  perform public._assert_num('F8 partial payment reduces the follow-up amount',
    (select f.total_outstanding from public.get_follow_up_today(v_as_of) f where f.lease_id = v_a), 30000);
end $$;


\echo ''
\echo '=== CASE 9: expected-date resolution ============================='
do $$
declare
  v_as_of date := (select as_of from t_ref);
  v_kept   uuid;
  v_missed uuid;
  v_early  uuid;
  v_n      int;
begin
  delete from public.payments;
  delete from public.rent_dues;
  delete from public.expected_payment_history;
  delete from public.leases;

  -- Expected yesterday and actually paid -> 'kept'.
  -- The payment is recorded BEFORE the expected date is put on file, so this
  -- case is resolved by the nightly job rather than by the balance-cleared
  -- trigger (which is exercised separately below).
  v_kept := public._mk_lease('R9a', 50000, 5);
  perform public._mk_due(v_kept, '2026-06-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_kept, 50000, v_as_of - 1, 'UPI');
  update public.leases set expected_payment_date = v_as_of - 1 where id = v_kept;

  -- Expected yesterday and still unpaid -> 'missed'
  v_missed := public._mk_lease('R9b', 50000, 5);
  perform public._mk_due(v_missed, '2026-06-01', 50000);
  update public.leases set expected_payment_date = v_as_of - 1 where id = v_missed;

  v_n := public.resolve_expected_payment_dates(v_as_of);
  perform public._assert_num('C9 two expected dates resolved', v_n, 2);

  perform public._assert_text('C9 paid lease recorded as kept',
    (select h.outcome::text from public.expected_payment_history h where h.lease_id = v_kept), 'kept');
  perform public._assert_text('C9 unpaid lease recorded as missed',
    (select h.outcome::text from public.expected_payment_history h where h.lease_id = v_missed), 'missed');
  perform public._assert_num('C9 missed balance snapshotted',
    (select h.balance_at_time from public.expected_payment_history h where h.lease_id = v_missed), 50000);
  perform public._assert('C9 expected dates cleared after resolution',
    not exists (select 1 from public.leases l
                where l.id in (v_kept, v_missed) and l.expected_payment_date is not null));

  -- Still-future expected dates are left alone.
  v_early := public._mk_lease('R9c', 50000, 5);
  perform public._mk_due(v_early, '2026-07-01', 50000);
  update public.leases set expected_payment_date = v_as_of + 5 where id = v_early;
  perform public._assert_num('C9 future expected date untouched',
    public.resolve_expected_payment_dates(v_as_of), 0);

  -- Paying early resolves the date immediately via the trigger, so the tenant
  -- drops off the follow-up list without waiting for the nightly job.
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_early, 50000, v_as_of, 'Bank transfer');
  perform public._assert_text('C9 early payment logged as kept by trigger',
    (select h.outcome::text from public.expected_payment_history h where h.lease_id = v_early), 'kept');
  perform public._assert('C9 early payment cleared the expected date',
    (select l.expected_payment_date from public.leases l where l.id = v_early) is null);

  -- A partial payment must NOT clear the expected date.
  update public.leases set expected_payment_date = v_as_of + 2 where id = v_early;
  perform public._mk_due(v_early, '2026-08-01', 50000);
  insert into public.payments (lease_id, amount, paid_date, mode) values (v_early, 10000, v_as_of, 'Cash');
  perform public._assert('C9 partial payment keeps the expected date',
    (select l.expected_payment_date from public.leases l where l.id = v_early) = v_as_of + 2);
end $$;


\echo ''
\echo '=== CASE 10: audit log is written by triggers ===================='
do $$
declare
  v_lease uuid;
  v_pay   uuid;
begin
  delete from public.audit_log;

  v_lease := public._mk_lease('A10', 50000, 5);
  perform public._assert_num('C10 lease insert audited',
    (select count(*) from public.audit_log a
     where a.entity = 'leases' and a.entity_id = v_lease and a.action = 'insert'), 1);

  -- due_day rather than rent: the audit payload is to_jsonb of the whole row, so
  -- any column proves the before/after capture, and this is one the lease still
  -- has. _mk_lease created it on the 5th.
  update public.leases set due_day = 15 where id = v_lease;
  perform public._assert_num('C10 lease update audited with before/after',
    (select count(*) from public.audit_log a
     where a.entity = 'leases' and a.entity_id = v_lease and a.action = 'update'
       and (a.before->>'due_day')::int = 5
       and (a.after ->>'due_day')::int = 15), 1);

  -- A no-op update should not create noise.
  update public.leases set due_day = 15 where id = v_lease;
  perform public._assert_num('C10 no-op update not audited',
    (select count(*) from public.audit_log a
     where a.entity = 'leases' and a.entity_id = v_lease and a.action = 'update'), 1);

  insert into public.payments (lease_id, amount, paid_date, mode)
  values (v_lease, 1000, '2026-07-01', 'Cash') returning id into v_pay;
  perform public._assert_num('C10 payment insert audited',
    (select count(*) from public.audit_log a
     where a.entity = 'payments' and a.entity_id = v_pay and a.action = 'insert'), 1);

  delete from public.payments where id = v_pay;
  perform public._assert_num('C10 payment delete audited',
    (select count(*) from public.audit_log a
     where a.entity = 'payments' and a.entity_id = v_pay and a.action = 'delete'), 1);
end $$;

\echo ''
\echo '=== CASE 11: randomised cross-check of the two implementations ===='
-- get_lease_balance() walks periods one at a time; get_follow_up_today() derives
-- the same numbers set-based, for speed across 700+ properties. That is the one
-- place in this system where the same rule is expressed twice, so it is the one
-- place a silent divergence could hide.
--
-- This generates messy data on purpose -- skipped months, zero-amount periods,
-- overpayments, payments before the first due date, expected dates in the past,
-- today and the future -- then checks three invariants across every lease:
--
--   1. the per-period breakdown sums to total_outstanding
--   2. total_due - total_paid + credit = total_outstanding
--   3. the follow-up list's membership, totals and oldest-unpaid date match a
--      direct re-implementation of Section 7.3's rule on top of the FIFO function
do $$
declare
  v_as_of      date := (select as_of from t_ref);
  v_lease      uuid;
  v_month      date;
  v_amount     numeric;
  i            int;
  j            int;
  v_bal        jsonb;
  v_row        record;
  v_leases     int := 0;
  v_sum_bad    int := 0;
  v_ident_bad  int := 0;
  v_total_bad  int := 0;
  v_oldest_bad int := 0;
  v_expected   uuid[] := '{}';
  v_actual     uuid[] := '{}';
  v_detail     text := '';
begin
  delete from public.payments;
  delete from public.rent_dues;
  delete from public.expected_payment_history;
  delete from public.leases;

  perform setseed(0.42);

  for i in 1..40 loop
    v_lease := public._mk_lease('Z' || i, ((floor(random() * 8) + 1) * 5000)::numeric, (floor(random() * 28) + 1)::int);

    -- 0 to 6 periods, walking backwards from this month, months sometimes repeated
    -- (rejected by the unique constraint, which is the point) and sometimes zero.
    for j in 0..(floor(random() * 7))::int loop
      v_month  := (date_trunc('month', v_as_of) - (j || ' months')::interval)::date;
      v_amount := (case when random() < 0.1 then 0 else (floor(random() * 8) + 1) * 5000 end)::numeric;
      begin
        perform public._mk_due(v_lease, v_month, v_amount, (floor(random() * 31) + 1)::int);
      exception
        when unique_violation then null;
      end;
    end loop;

    -- 0 to 3 payments, sized to under-, exactly- and over-pay across the range.
    for j in 1..(floor(random() * 4))::int loop
      insert into public.payments (lease_id, amount, paid_date, mode)
      values (v_lease, ((floor(random() * 12) + 1) * 5000)::numeric,
              v_as_of - (floor(random() * 90))::int, 'UPI');
    end loop;

    -- Expected date set after the payments, so the balance-cleared trigger does
    -- not resolve it and the fixture stays as generated.
    if random() < 0.4 then
      update public.leases
         set expected_payment_date = v_as_of + (floor(random() * 11) - 5)::int
       where id = v_lease;
    end if;
  end loop;

  -- Invariants 1 and 2, plus an independent rebuild of the Section 7.3 rule.
  for v_row in select l.id, l.expected_payment_date from public.leases l loop
    v_bal    := public.get_lease_balance(v_row.id, v_as_of);
    v_leases := v_leases + 1;

    if (select coalesce(sum((p ->> 'outstanding')::numeric), 0)
        from jsonb_array_elements(v_bal -> 'periods') p) <> (v_bal ->> 'total_outstanding')::numeric
    then
      v_sum_bad := v_sum_bad + 1;
      v_detail  := v_detail || format(' [breakdown %s]', v_row.id);
    end if;

    if (v_bal ->> 'total_due')::numeric - (v_bal ->> 'total_paid')::numeric
       + (v_bal ->> 'credit')::numeric <> (v_bal ->> 'total_outstanding')::numeric
    then
      v_ident_bad := v_ident_bad + 1;
      v_detail    := v_detail || format(' [identity %s]', v_row.id);
    end if;

    if (v_bal ->> 'total_outstanding')::numeric > 0
       and (
         (v_row.expected_payment_date is not null and v_row.expected_payment_date <= v_as_of)
         or (v_row.expected_payment_date is null
             and (v_bal ->> 'oldest_unpaid_due_date') is not null
             and (v_bal ->> 'oldest_unpaid_due_date')::date < v_as_of)
       )
    then
      v_expected := v_expected || v_row.id;
    end if;
  end loop;

  perform public._assert('C11 generated a non-trivial fixture', v_leases = 40, format('leases=%s', v_leases));
  perform public._assert_num('C11 breakdown always sums to the total', v_sum_bad, 0);
  perform public._assert_num('C11 due - paid + credit = outstanding, always', v_ident_bad, 0);

  -- Invariant 3.
  for v_row in select * from public.get_follow_up_today(v_as_of) loop
    v_actual := v_actual || v_row.lease_id;
    v_bal    := public.get_lease_balance(v_row.lease_id, v_as_of);

    if v_row.total_outstanding <> (v_bal ->> 'total_outstanding')::numeric then
      v_total_bad := v_total_bad + 1;
      v_detail    := v_detail || format(' [total %s: list=%s fifo=%s]',
                       v_row.lease_id, v_row.total_outstanding, v_bal ->> 'total_outstanding');
    end if;

    if coalesce(v_row.oldest_unpaid_due_date::text, '') <> coalesce(v_bal ->> 'oldest_unpaid_due_date', '') then
      v_oldest_bad := v_oldest_bad + 1;
      v_detail     := v_detail || format(' [oldest %s: list=%s fifo=%s]',
                        v_row.lease_id, v_row.oldest_unpaid_due_date, v_bal ->> 'oldest_unpaid_due_date');
    end if;
  end loop;

  perform public._assert('C11 the follow-up list is not empty',
    array_length(v_actual, 1) > 0, format('rows=%s', coalesce(array_length(v_actual, 1), 0)));
  perform public._assert_num('C11 every list total matches the FIFO walk', v_total_bad, 0);
  perform public._assert_num('C11 every list oldest-unpaid date matches the FIFO walk', v_oldest_bad, 0);

  perform public._assert(
    'C11 list membership matches the Section 7.3 rule rebuilt on get_lease_balance',
    (select count(*) from (
       select unnest(v_expected) except select unnest(v_actual)
       union all
       select unnest(v_actual) except select unnest(v_expected)
     ) diff) = 0,
    format('expected %s rows, list returned %s;%s',
           coalesce(array_length(v_expected, 1), 0),
           coalesce(array_length(v_actual, 1), 0),
           coalesce(nullif(v_detail, ''), ' no per-lease detail')));

  -- Sort order: urgency ascending, never a later date above an earlier one.
  perform public._assert('C11 rows come back in urgency order',
    not exists (
      select 1 from (
        select f.urgency_date,
               lag(f.urgency_date) over () as previous
        from public.get_follow_up_today(v_as_of) f
      ) ordered
      where previous is not null and urgency_date < previous));
end $$;

\echo ''
\echo '=== FIFO / business-logic suite passed ==========================='

rollback;
