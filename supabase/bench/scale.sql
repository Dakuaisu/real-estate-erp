-- =============================================================================
-- supabase/bench/scale.sql
-- A portfolio the size of the real one, and timings for every screen's query.
--
--   npm run bench
--
-- The runner builds and drops a scratch database. This fixture inserts 700
-- properties, 1,000 leases and 24,000 unpriced rent reminders (2,664 unticked),
-- plus electricity, charges and their payments.
--
-- This exists because the app was once unusably slow at this size and nothing in
-- the test suite noticed. Timings below run as `authenticated` with RLS on.
-- The manager must see 40 properties, 80 leases and 1,920 reminders.
-- Local Postgres 17, 29 Nov 2026 (first/warm follow-up): 17.0/15.0 ms owner,
-- 8.0/7.7 ms manager, returning 399/31 rows. Counting reminders took 1.4/2.5 ms;
-- the one-property unit directory took 2.3/3.2 ms. Timings are reference points.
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

insert into public.leases (id, unit_id, tenant_id, due_day, status, start_date, electricity_rate)
select ('d0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('b0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       ('c0000000-0000-4000-8000-' || lpad(g::text, 12, '0'))::uuid,
       (g % 28) + 1,
       case when g % 11 = 0 then 'ended' else 'active' end::lease_status,
       date '2024-06-01',
       case when g % 3 = 0 then 11.5 else null end
from generate_series(1, 1000) g;

-- 24 reminders per lease. Leave eight unticked on a third of the leases.
insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
select l.id,
       (date '2024-07-01' + (m || ' months')::interval)::date,
       (date '2024-07-01' + (m || ' months')::interval + interval '1 month' - interval '1 day')::date,
       (date '2024-07-01' + (m || ' months')::interval + ((least(l.due_day, 28) - 1) || ' days')::interval)::date,
       case when m < 16 or right(l.id::text, 12)::int % 3 <> 0
            then (date '2024-07-28' + m * interval '1 month') at time zone 'Asia/Kolkata' end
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

-- Pay the non-rent bills, except the last few months on a slice of leases.
insert into public.payments (lease_id, amount, paid_date, mode)
select rd.lease_id, rd.amount, rd.due_date, 'UPI'
from public.rent_dues rd
where rd.amount > 0 and (rd.period_start < '2026-04-01' or rd.lease_id::text !~ '[0369]$');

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
union all select 'rent_periods', count(*) from public.rent_periods
union all select 'unticked reminders', count(*) from public.rent_periods where settled_at is null
union all select 'rent_dues', count(*) from public.rent_dues
union all select 'payments', count(*) from public.payments
union all select 'electricity_readings', count(*) from public.electricity_readings;

\timing on
set role authenticated;

\echo ''
\echo '### OWNER — the whole portfolio ###'
select set_config('request.jwt.claim.sub','11111111-1111-1111-1111-111111111111', false);
\echo '-- follow up today (twice: the second is the warm number) --'
select count(*) from public.get_follow_up_today('2026-07-01');
select count(*) from public.get_follow_up_today('2026-07-01');
\echo '-- visible reminders --'
select count(*) from public.rent_periods;
\echo '-- tenant directory --'
select count(*) from public.get_tenant_directory();
\echo '-- unit directory (one property) --'
select count(*) from public.get_unit_directory('a0000000-0000-4000-8000-000000000001');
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
\echo '-- follow up today (twice) --'
select count(*) from public.get_follow_up_today('2026-07-01');
select count(*) from public.get_follow_up_today('2026-07-01');
\echo '-- visible reminders --'
select count(*) from public.rent_periods;
\echo '-- tenant directory --'
select count(*) from public.get_tenant_directory();
\echo '-- unit directory (one property) --'
select count(*) from public.get_unit_directory('a0000000-0000-4000-8000-000000000001');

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
       pg_size_pretty(length((select jsonb_agg(to_jsonb(f)) from public.get_follow_up_today('2026-07-01') f)::text)::bigint)
union all
select 'get_tenant_directory',
       pg_size_pretty(length((select jsonb_agg(to_jsonb(d)) from public.get_tenant_directory() d)::text)::bigint)
union all
select 'get_unit_directory (one property)',
       pg_size_pretty(length((select jsonb_agg(to_jsonb(u))
         from public.get_unit_directory('a0000000-0000-4000-8000-000000000001') u)::text)::bigint);

\echo ''
\echo '### scope is still correct (must be 80 / 40, not 1000 / 700) ###'
select set_config('request.jwt.claim.sub','33333333-3333-3333-3333-333333333333', false);
select count(*) as leases_visible from public.leases;
select count(*) as properties_visible from public.properties;
reset role;
