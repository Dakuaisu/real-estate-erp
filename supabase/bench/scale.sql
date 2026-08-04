-- =============================================================================
-- supabase/bench/scale.sql
-- A portfolio the size of the real one, and timings for every screen's query.
--
--   npm run bench
--
-- Run it against a THROWAWAY database. It inserts 700 properties, 1,000 leases,
-- 34,000 rent periods and 22,000 payments and does not clean up after itself;
-- the runner builds a scratch database for it and drops it again.
--
-- This exists because the app was once unusably slow at this size and nothing in
-- the test suite noticed — every assertion passed against a handful of rows. The
-- numbers to beat, measured on the migrations as they stand (owner_admin, best
-- of five, as a real `authenticated` session with RLS enforced):
--
--                          before 20260804000400   now
--     get_lease_balance            9.1 ms          2.4 ms
--     get_lease_page              30.4 ms          6.4 ms
--     get_tenant_directory        27.1 ms         17.2 ms
--     get_follow_up_today         74.8 ms         56.7 ms
--     get_unit_directory (one)     fast            fast
--     get_expiring_soon           ~15 ms          ~15 ms
--
-- Two rewrites got it here. 20260801000100 replaced per-row can_access_*() calls
-- with set membership, which took the three list screens from 18.9 s, 11.7 s and
-- 12.0 s to tens of milliseconds. 20260804000400 then stopped a portfolio-wide
-- reader building those sets at all — for an owner or an accountant the answer
-- is always yes, and the id-set SubPlan is now reported as "never executed".
--
-- If any of these creeps back into hundreds of milliseconds, a policy or a query
-- has gone back to being evaluated per row — start there.
--
-- The property_manager's visible-row counts at this scale, which must not move
-- when a policy is touched (03_manager_scope_test.sql asserts the same thing at
-- fixture scale):
--
--     properties 40 · units 80 · leases 80 · payments 1584 · rent_dues 2712
--     follow-up rows 80
-- =============================================================================
\timing off
set client_min_messages to warning;

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@bench.test'),
  ('33333333-3333-3333-3333-333333333333', 'pm@bench.test');
insert into public.profiles (id, role, name, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner_admin',      'Owner',   'owner@bench.test'),
  ('33333333-3333-3333-3333-333333333333', 'property_manager', 'Manager', 'pm@bench.test');

insert into public.properties (id, name, type)
select ('a0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       'Property ' || g, 'residential'
from generate_series(1, 700) g;

-- ~1.4 units per property.
insert into public.units (id, property_id, label)
select ('b0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('a0000000-0000-4000-8000-' || lpad((((g - 1) % 700) + 1)::text, 12, '0'))::uuid,
       'Unit ' || g
from generate_series(1, 1000) g;

insert into public.tenants (id, name, phone)
select ('c0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       'Tenant ' || g, '+9190' || lpad(g::text, 8, '0')
from generate_series(1, 1000) g;

insert into public.leases (id, unit_id, tenant_id, rent_amount, due_day, status, start_date, electricity_rate)
select ('d0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('b0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('c0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       20000 + (g % 40) * 1000,
       (g % 28) + 1,
       case when g % 11 = 0 then 'ended' else 'active' end::lease_status,
       date '2024-06-01',
       case when g % 3 = 0 then 11.5 else null end
from generate_series(1, 1000) g;

-- 24 months of rent for every lease: 24,000 rows.
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)
select l.id,
       (date '2024-07-01' + (m || ' months')::interval)::date,
       (date '2024-07-01' + (m || ' months')::interval + interval '1 month' - interval '1 day')::date,
       (date '2024-07-01' + (m || ' months')::interval + ((least(l.due_day, 28) - 1) || ' days')::interval)::date,
       l.rent_amount, 'rent'
from public.leases l cross join generate_series(0, 23) m;

-- Electricity on a third of them, 12 months each.
insert into public.electricity_readings
  (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
select l.id,
       (date '2025-07-01' + (m || ' months')::interval)::date,
       (date '2025-07-01' + (m || ' months')::interval + interval '1 month' - interval '1 day')::date,
       m * 150, (m + 1) * 150, 11.5
from public.leases l cross join generate_series(0, 11) m
where l.electricity_rate is not null;

-- A recurring charge on a quarter of leases, back-filled 24 months.
insert into public.lease_charges (id, lease_id, name, amount, start_month)
select ('e0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('d0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       'CAM', 2500, date '2024-07-01'
from generate_series(1, 1000, 4) g;

insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
select lc.lease_id,
       (date '2024-07-01' + (m || ' months')::interval)::date,
       (date '2024-07-01' + (m || ' months')::interval + interval '1 month' - interval '1 day')::date,
       (date '2024-07-01' + (m || ' months')::interval + interval '4 days')::date,
       lc.amount, 'charge', lc.name, lc.id
from public.lease_charges lc cross join generate_series(0, 23) m;

-- Payments: most leases mostly paid, a slice in arrears.
insert into public.payments (lease_id, amount, paid_date, mode)
select l.id, l.rent_amount, (date '2024-07-05' + (m || ' months')::interval)::date, 'UPI'
from public.leases l cross join generate_series(0, 21) m
where (l.id::text ~ '[0-8]$');

insert into public.property_assignments (user_id, property_id)
select '33333333-3333-3333-3333-333333333333',
       ('a0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid
from generate_series(1, 40) g;

analyze;

\echo ''
\echo '### VOLUME ###'
select 'properties' t, count(*) from public.properties
union all select 'units', count(*) from public.units
union all select 'leases', count(*) from public.leases
union all select 'rent_dues', count(*) from public.rent_dues
union all select 'payments', count(*) from public.payments
union all select 'electricity_readings', count(*) from public.electricity_readings;

\timing on
set role authenticated;

\echo ''
\echo '### OWNER — the whole portfolio ###'
select set_config('request.jwt.claim.sub','11111111-1111-1111-1111-111111111111', false);
\echo '-- follow up today (twice: the second is the warm number) --'
select count(*) from public.get_follow_up_today();
select count(*) from public.get_follow_up_today();
\echo '-- tenant directory --'
select count(*) from public.get_tenant_directory();
\echo '-- unit directory --'
select count(*) from public.get_unit_directory();
\echo '-- coming up --'
select count(*) from public.get_expiring_soon(60);
\echo '-- one lease page (replaces nine round trips) --'
select public.get_lease_page('d0000000-0000-4000-8000-000000000001') is not null;
\echo '-- plain lists --'
select count(*) from public.leases;
select count(*) from public.properties;

\echo ''
\echo '### MANAGER — 40 of 700 properties ###'
select set_config('request.jwt.claim.sub','33333333-3333-3333-3333-333333333333', false);
select count(*) from public.get_follow_up_today();
select count(*) from public.get_tenant_directory();
select count(*) from public.get_unit_directory();
select count(*) from public.leases;

\echo ''
\echo '### RESPONSE SIZE — what actually crosses the network ###'
-- Execution time is only half the story. Consolidating requests into one RPC
-- trades round trips for payload, and an unbounded payload just moves the wait
-- from latency to download — which is worse on a phone, not better. These are
-- the numbers that catch that.
select set_config('request.jwt.claim.sub','11111111-1111-1111-1111-111111111111', false);
select 'get_lease_page (capped)' as response,
       pg_size_pretty(length(public.get_lease_page('d0000000-0000-4000-8000-000000000001')::text)::bigint) as size
union all
select 'get_lease_page (uncapped, for comparison)',
       pg_size_pretty(length(public.get_lease_page(
         'd0000000-0000-4000-8000-000000000001', 100000, 100000, 100000)::text)::bigint)
union all
select 'get_tenant_page',
       pg_size_pretty(length(public.get_tenant_page('c0000000-0000-4000-8000-000000000001')::text)::bigint)
union all
select 'get_follow_up_today (whole portfolio)',
       pg_size_pretty(length((select jsonb_agg(to_jsonb(f)) from public.get_follow_up_today() f)::text)::bigint)
union all
select 'get_tenant_directory',
       pg_size_pretty(length((select jsonb_agg(to_jsonb(d)) from public.get_tenant_directory() d)::text)::bigint)
union all
select 'get_unit_directory (one property)',
       pg_size_pretty(length((select jsonb_agg(to_jsonb(u))
         from public.get_unit_directory('a0000000-0000-4000-8000-000000000001') u)::text)::bigint);

\echo ''
\echo '### scope is still correct (must be 80 / 40, not 1000 / 700) ###'
select count(*) as leases_visible from public.leases;
select count(*) as properties_visible from public.properties;
reset role;
