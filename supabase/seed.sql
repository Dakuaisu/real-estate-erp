-- =============================================================================
-- seed.sql — DEMO DATA FOR LOCAL DEVELOPMENT ONLY. Never run this on the
-- hosted project.
--
-- Runs automatically on `supabase start` and `supabase db reset`. It is NOT run
-- by `supabase db push`, so it cannot reach the hosted database that way — but
-- it would do damage if pasted into the dashboard SQL editor, hence the guard
-- below, which aborts if the database already holds any properties or leases.
--
-- Staff accounts are NOT created here: auth.users has internal columns that
-- shift between GoTrue versions, and hand-writing them is how local seeds break
-- on upgrade. `npm run seed:local` creates them through the Auth admin API
-- instead — the same path the Staff screen uses — and inserts the matching
-- profiles and property assignments.
--
-- The data below is shaped to put every screen state in front of you at once:
--   * badly overdue with no expected date
--   * part paid and still overdue
--   * fully up to date (so it correctly does NOT appear on the follow-up list)
--   * an expected payment date falling today
--   * an expected payment date already missed (the most urgent row)
--   * an overpayment carrying a credit forward
--
-- All dates are relative to the day you run it, so the follow-up list is
-- populated whenever that happens.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- The guard.
--
-- It used to ask only about properties and leases, which is the one question a
-- BRAND-NEW PRODUCTION DATABASE answers exactly the same way a fresh local one
-- does: no to both. So during the window between applying the migrations and
-- entering the first real record — precisely the window a deployment is in —
-- this file would have loaded demo tenants and payments into the client's
-- production database without a word of objection, and the header three lines
-- above would have been wrong.
--
-- There is no reliable way for SQL to tell hosted Supabase from the local Docker
-- stack; they are the same stack. So the guard asks the widest form of the only
-- question that can be answered: does ANYTHING exist here yet? On production the
-- first action after the migrations is creating the owner's auth user and
-- profile (README 2.4), so from that moment this file can never run. On a fresh
-- `supabase db reset` every one of these is empty and the seed proceeds — note
-- that `npm run seed:local` creates the staff accounts AFTER this runs, so
-- auth.users is legitimately empty at this point.
--
-- Residual window: a database that has had its migrations applied and nothing
-- else. If that worries you for a given deployment, delete this file on the
-- branch you deploy — nothing outside local development references it except
-- config.toml's [db.seed].
-- -----------------------------------------------------------------------------
do $$
declare
  v_found text;
begin
  select t into v_found from (
    -- The explicit ::text is not decoration: a bare literal is `unknown`, and
    -- pinning the first branch fixes the column type for the whole UNION.
    select 'properties'::text as t where exists (select 1 from public.properties limit 1)
    union all
    select 'leases'     where exists (select 1 from public.leases limit 1)
    union all
    select 'tenants'    where exists (select 1 from public.tenants limit 1)
    union all
    select 'units'      where exists (select 1 from public.units limit 1)
    union all
    select 'payments'   where exists (select 1 from public.payments limit 1)
    union all
    select 'profiles'   where exists (select 1 from public.profiles limit 1)
    union all
    select 'auth.users' where exists (select 1 from auth.users limit 1)
  ) hits limit 1;

  if v_found is not null then
    raise exception
      'seed.sql refuses to run: this database already contains rows in %. This file is demo data for a fresh LOCAL database only (supabase db reset) and must never be run against the hosted project.', v_found;
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- Properties
-- -----------------------------------------------------------------------------
insert into public.properties (id, name, type, address, type_specific_fields) values
  ('10000000-0000-4000-8000-000000000001', 'Andheri Residency', 'residential',
   'Andheri West, Mumbai 400053', '{}'::jsonb),
  ('10000000-0000-4000-8000-000000000002', 'BKC Business Centre', 'commercial',
   'Bandra Kurla Complex, Mumbai 400051',
   '{"cam_charges": 18000, "cam_terms": "Billed monthly with rent, revised each April.", "escalation_clause": "10% every 3 years"}'::jsonb),
  ('10000000-0000-4000-8000-000000000003', 'Bhiwandi Warehouse', 'industrial',
   'Bhiwandi, Thane 421302', '{}'::jsonb);


-- -----------------------------------------------------------------------------
-- Units
-- -----------------------------------------------------------------------------
insert into public.units (id, property_id, label) values
  ('20000000-0000-4000-8000-000000000001', '10000000-0000-4000-8000-000000000001', 'Flat 101'),
  ('20000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-000000000001', 'Flat 102'),
  ('20000000-0000-4000-8000-000000000003', '10000000-0000-4000-8000-000000000001', 'Flat 103'),
  ('20000000-0000-4000-8000-000000000004', '10000000-0000-4000-8000-000000000002', 'Office 3A'),
  ('20000000-0000-4000-8000-000000000005', '10000000-0000-4000-8000-000000000002', 'Office 4B'),
  ('20000000-0000-4000-8000-000000000006', '10000000-0000-4000-8000-000000000003', 'Shed 1');


-- -----------------------------------------------------------------------------
-- Tenants. Numbers are in the reserved 999-prefix test range so that a stray tap
-- on "Call" or "Message on WhatsApp" cannot reach a real person.
-- -----------------------------------------------------------------------------
insert into public.tenants (id, name, phone, email) values
  ('30000000-0000-4000-8000-000000000001', 'Anil Sharma',        '+919990000001', null),
  ('30000000-0000-4000-8000-000000000002', 'Meera Iyer',         '+919990000002', 'meera@example.test'),
  ('30000000-0000-4000-8000-000000000003', 'Rakesh Patel',       '+919990000003', null),
  ('30000000-0000-4000-8000-000000000004', 'Sunrise Traders',    '+919990000004', 'accounts@sunrise.test'),
  ('30000000-0000-4000-8000-000000000005', 'Deepa Nair',         '+919990000005', null),
  ('30000000-0000-4000-8000-000000000006', 'Konkan Logistics',   '+919990000006', null);


-- -----------------------------------------------------------------------------
-- Leases
-- -----------------------------------------------------------------------------
-- electricity_rate is set on three of the six, so the local database shows both
-- a sub-metered lease and one where electricity is not billed at all.
insert into public.leases (id, unit_id, tenant_id, due_day, deposit, electricity_rate, escalation_terms) values
  ('40000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001',
   '30000000-0000-4000-8000-000000000001', 5,  64000, 11.50, null),
  ('40000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000002',
   '30000000-0000-4000-8000-000000000002', 5,  56000, 11.50, null),
  ('40000000-0000-4000-8000-000000000003', '20000000-0000-4000-8000-000000000003',
   '30000000-0000-4000-8000-000000000003', 5,  90000, null, null),
  ('40000000-0000-4000-8000-000000000004', '20000000-0000-4000-8000-000000000004',
   '30000000-0000-4000-8000-000000000004', 5, 360000, 14.00,
   '{"notes": "10% every 3 years from the commencement date"}'::jsonb),
  ('40000000-0000-4000-8000-000000000005', '20000000-0000-4000-8000-000000000005',
   '30000000-0000-4000-8000-000000000005', 5, 255000, null, null),
  ('40000000-0000-4000-8000-000000000006', '20000000-0000-4000-8000-000000000006',
   '30000000-0000-4000-8000-000000000006', 5, 120000, null, null);


-- -----------------------------------------------------------------------------
-- Rent reminders, for the three (or two) whole months before this one — so every
-- due date is safely in the past whichever day of the month you run this.
--
-- Reminders, not dues. Rakesh has ticked every month; Meera and Deepa have
-- ticked their oldest month. Konkan owes only rent, with no money ledger lines.
-- -----------------------------------------------------------------------------
insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
select l.id,
       (date_trunc('month', current_date) - (m.n || ' months')::interval)::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '1 month' - interval '1 day')::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '4 days')::date,
       case when l.id = '40000000-0000-4000-8000-000000000003'
              or (l.id = '40000000-0000-4000-8000-000000000002' and m.n = 3)
              or (l.id = '40000000-0000-4000-8000-000000000005' and m.n = 2)
            then (date_trunc('month', current_date) - m.n * interval '1 month' + interval '6 days')
                 at time zone 'Asia/Kolkata' end
from public.leases l
cross join generate_series(1, 3) as m(n)
where m.n <= case
        -- The two commercial tenants and the warehouse are two months in.
        when l.id in ('40000000-0000-4000-8000-000000000004',
                      '40000000-0000-4000-8000-000000000005',
                      '40000000-0000-4000-8000-000000000006') then 2
        else 3
      end;


-- -----------------------------------------------------------------------------
-- Meter readings for the sub-metered leases, for the last two whole months.
--
-- Nothing is inserted into rent_dues here: the reading trigger raises the
-- electricity charge itself, which is also the only way it happens in the
-- running system. recorded_by stays null for the same reason payments below do.
-- -----------------------------------------------------------------------------
insert into public.electricity_readings
  (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
select l.id,
       (date_trunc('month', current_date) - (m.n || ' months')::interval)::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '1 month' - interval '1 day')::date,
       -- A continuous meter: this month opens where the previous month closed.
       (4000 + (3 - m.n) * 180)::numeric,
       (4000 + (4 - m.n) * 180)::numeric,
       l.electricity_rate
from public.leases l
cross join generate_series(1, 2) as m(n)
where l.electricity_rate is not null;


-- -----------------------------------------------------------------------------
-- Terms, so the lifecycle screens have something real to show.
--
-- Dates are relative to today, so the demo stays current however long after this
-- was written the database is created. One agreement is deliberately close to
-- expiry and one is unregistered, which is what puts rows on "Coming up".
-- -----------------------------------------------------------------------------
update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '11 months')::date,
  end_date            = (date_trunc('month', current_date) + interval '25 days')::date,
  possession_date     = (date_trunc('month', current_date) - interval '11 months')::date,
  notice_period_days  = 60,
  lock_in_months      = 11,
  registration_status = 'registered',
  registration_number = 'MH-AND-2025-004411',
  registration_date   = (date_trunc('month', current_date) - interval '11 months')::date,
  stamp_duty_paid_by  = 'tenant',
  utilities_paid_by   = 'tenant'
where id = '40000000-0000-4000-8000-000000000001';

update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '3 months')::date,
  notice_period_days  = 30,
  registration_status = 'pending',
  utilities_paid_by   = 'tenant',
  -- Notice served: this one shows as "On notice" on the property page.
  notice_given_on     = (current_date - 12)
where id = '40000000-0000-4000-8000-000000000002';

update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '3 months')::date,
  notice_period_days  = 30,
  registration_status = 'not_required'
where id = '40000000-0000-4000-8000-000000000003';

update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '2 months')::date,
  end_date            = (date_trunc('month', current_date) + interval '34 months')::date,
  notice_period_days  = 90,
  lock_in_months      = 36,
  registration_status = 'registered',
  registration_number = 'MH-BKC-2026-118820',
  stamp_duty_paid_by  = 'shared',
  utilities_paid_by   = 'tenant',
  brokerage_amount    = 120000,
  brokerage_paid_by   = 'landlord',
  parking_slots       = 4
where id = '40000000-0000-4000-8000-000000000004';

update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '2 months')::date,
  notice_period_days  = 90,
  registration_status = 'pending',
  parking_slots       = 2
where id = '40000000-0000-4000-8000-000000000005';

update public.leases set
  start_date          = (date_trunc('month', current_date) - interval '2 months')::date,
  notice_period_days  = 90,
  registration_status = 'not_required'
where id = '40000000-0000-4000-8000-000000000006';

-- One unit taken out of circulation deliberately, to show a stored state
-- overriding the derived one.
update public.units set availability = 'under_maintenance',
       availability_note = 'Bathroom re-tiling, back at the end of the month'
where id = '20000000-0000-4000-8000-000000000003';


-- -----------------------------------------------------------------------------
-- Recurring charges, and the lines they have already raised.
--
-- The lines are inserted directly rather than by running generation, so the seed
-- stays a single deterministic pass: generation only ever raises the month whose
-- due day it is called for, and re-deriving that here would be more moving parts
-- than the demo needs.
-- -----------------------------------------------------------------------------
insert into public.lease_charges (id, lease_id, name, category, amount, start_month) values
  ('50000000-0000-4000-8000-000000000001', '40000000-0000-4000-8000-000000000004',
   'CAM', 'cam', 18000, (date_trunc('month', current_date) - interval '2 months')::date),
  ('50000000-0000-4000-8000-000000000002', '40000000-0000-4000-8000-000000000004',
   'Parking', 'parking', 8000, (date_trunc('month', current_date) - interval '2 months')::date),
  ('50000000-0000-4000-8000-000000000003', '40000000-0000-4000-8000-000000000005',
   'CAM', 'cam', 12000, (date_trunc('month', current_date) - interval '2 months')::date);

insert into public.rent_dues
  (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
select lc.lease_id,
       (date_trunc('month', current_date) - (m.n || ' months')::interval)::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '1 month' - interval '1 day')::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '4 days')::date,
       lc.amount, 'charge', lc.name, lc.id
from public.lease_charges lc
cross join generate_series(1, 2) as m(n)
on conflict (lease_id, period_start, lease_charge_id)
  where lease_charge_id is not null do nothing;

-- A one-off, to show a charge with no rule behind it.
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
values ('40000000-0000-4000-8000-000000000001',
        (date_trunc('month', current_date) - interval '1 month')::date,
        (date_trunc('month', current_date) - interval '1 day')::date,
        (date_trunc('month', current_date) - interval '1 month' + interval '4 days')::date,
        4500, 'charge', 'Society transfer fee');


-- -----------------------------------------------------------------------------
-- Deposits. Note lease 2: agreed 56,000, only 40,000 ever arrived — the case a
-- single "deposit received" flag could not represent.
-- -----------------------------------------------------------------------------
insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode, reason) values
  ('40000000-0000-4000-8000-000000000001', 'received', 64000,  current_date - 330, 'Bank transfer', null),
  ('40000000-0000-4000-8000-000000000002', 'received', 40000,  current_date - 95,  'UPI', null),
  ('40000000-0000-4000-8000-000000000004', 'received', 360000, current_date - 65,  'Bank transfer', null),
  ('40000000-0000-4000-8000-000000000005', 'received', 255000, current_date - 60,  'Bank transfer', null),
  ('40000000-0000-4000-8000-000000000005', 'deduction', 15000, current_date - 8,   null, 'Damaged partition');


-- -----------------------------------------------------------------------------
-- The other people on the agreements.
-- -----------------------------------------------------------------------------
insert into public.lease_parties (lease_id, role, name, phone, id_proof_type) values
  ('40000000-0000-4000-8000-000000000001', 'occupant',  'Sunita Sharma', '+919820000101', 'Aadhaar'),
  ('40000000-0000-4000-8000-000000000001', 'guarantor', 'Ramesh Sharma', '+919820000102', 'PAN'),
  ('40000000-0000-4000-8000-000000000004', 'authorized_contact', 'Vikram Shah', '+919820000103', null),
  ('40000000-0000-4000-8000-000000000004', 'co_lessee', 'Sunrise Holdings LLP', null, null);


-- -----------------------------------------------------------------------------
-- Payments. logged_by stays null: these predate any staff account, which is also
-- what a historical import would look like.
-- -----------------------------------------------------------------------------
insert into public.payments (lease_id, amount, paid_date, mode) values
  -- Meera has paid part of her electricity bill.
  ('40000000-0000-4000-8000-000000000002', 2500, current_date - 25, 'UPI'),
  -- Sunrise Traders has paid part of the electricity, CAM and parking balance.
  ('40000000-0000-4000-8000-000000000004', 30000, current_date - 12, 'Cheque');


-- -----------------------------------------------------------------------------
-- Expected payment dates. Set after the payments above so the balance-cleared
-- trigger does not resolve them while seeding.
--
-- In the app these are only ever set through the Log payment flow (Section 7.2);
-- writing them directly here is a seeding shortcut, not a second way in.
-- -----------------------------------------------------------------------------
update public.leases
   set expected_payment_date = current_date
 where id = '40000000-0000-4000-8000-000000000004';   -- due today

update public.leases
   set expected_payment_date = current_date - 4
 where id = '40000000-0000-4000-8000-000000000005';   -- missed 4 days ago


-- =============================================================================
-- The rest of the demo portfolio.
--
-- Appended to seed.sql rather than folded into it, and ADDITIVE on purpose. The
-- six leases above are not sample data — each one is a deliberately constructed
-- screen state (part paid, expected date missed, overpaid into credit, deposit
-- short) and the notes at the end of this file name them by tenant. Rewriting
-- them to make the list longer would trade something verified for something
-- merely bigger.
--
-- What this adds is the thing those six cannot show: a portfolio that looks like
-- a business. Twelve more properties across Mumbai, Thane and Navi Mumbai; 85
-- more units in a realistic mix of flats, offices, shops, sheds and godowns;
-- 72 tenancies with thirteen units deliberately left empty, because a building
-- with 100% occupancy is the first thing an experienced landlord disbelieves.
--
-- Every figure is generated from the row's own index rather than from random(),
-- so two people running this get the same database and can talk about "Flat 302
-- in Powai" and mean the same tenancy. All dates are relative to the day it
-- runs.
--
-- Phone numbers stay in the +9199900xxxxx range, as above, so a stray tap on
-- "Call" or "Message on WhatsApp" during a demo cannot reach a real person.
-- =============================================================================

-- The whole of the section below is ONE do-block, and has to be.
--
-- `supabase db reset` does not run this file the way psql does. The CLI splits
-- it into statements and hands them to Postgres as a single pgx batch, which
-- PARSES EVERY STATEMENT BEFORE EXECUTING ANY OF THEM. A statement that reads a
-- table an earlier statement created therefore fails at parse time, before the
-- create has run, and the whole seed dies on the first one:
--
--     Seeding data from supabase/seed.sql...
--     failed to send batch: ERROR: relation "_spec" does not exist (SQLSTATE 42P01)
--
-- Making the scratch tables permanent instead of temporary does NOT fix this —
-- the parse still happens first, and a permanent table that does not exist yet
-- is just as unparseable. Deferring the parse is what fixes it: PL/pgSQL plans
-- each statement when it reaches it, so inside a do-block the scratch tables
-- exist by the time anything reads them.
--
-- One block rather than one per section, deliberately. As a single statement it
-- cannot be split across batches, cannot be reordered, and holds no dependency
-- that crosses a statement boundary — so however the CLI decides to send this
-- file, there is nothing left for it to get wrong.
--
-- Two things to know before editing below:
--   * anything added here has to go INSIDE the block
--   * the body is left at its original indentation on purpose, so that
--     introducing the block was a ten-line diff rather than a six-hundred-line
--     one
-- -----------------------------------------------------------------------------
do $demo$
begin

create temporary table _spec (
  seq      int primary key,
  id       uuid,
  name     text,
  ptype    public.property_type,
  address  text,
  extras   jsonb,
  units    int,
  style    text,
  rent_lo  int,
  rent_hi  int,
  elec     numeric
);

insert into _spec values
  (4,  '10000000-0000-4000-8000-000000000004', 'Powai Lakeview Apartments', 'residential',
   'Hiranandani Gardens, Powai, Mumbai 400076', '{}'::jsonb, 9, 'flat', 38000, 55000, 11.50),
  (5,  '10000000-0000-4000-8000-000000000005', 'Chembur Garden Homes', 'residential',
   'Chembur East, Mumbai 400071', '{}'::jsonb, 6, 'flat', 26000, 34000, null),
  (6,  '10000000-0000-4000-8000-000000000006', 'Borivali Sai Krupa CHS', 'residential',
   'Borivali East, Mumbai 400066', '{}'::jsonb, 8, 'flat', 22000, 30000, null),
  (7,  '10000000-0000-4000-8000-000000000007', 'Thane Vasant Vihar', 'residential',
   'Ghodbunder Road, Thane West 400610', '{}'::jsonb, 9, 'flat', 18000, 26000, 10.75),
  (8,  '10000000-0000-4000-8000-000000000008', 'Malad Shanti Nivas', 'residential',
   'Malad West, Mumbai 400064', '{}'::jsonb, 6, 'flat', 24000, 32000, null),
  (9,  '10000000-0000-4000-8000-000000000009', 'Lower Parel Trade House', 'commercial',
   'Senapati Bapat Marg, Lower Parel, Mumbai 400013',
   '{"cam_charges": 45000, "cam_terms": "Billed monthly with rent, revised each April.", "escalation_clause": "15% every 3 years"}'::jsonb,
   8, 'office', 150000, 260000, 14.00),
  (10, '10000000-0000-4000-8000-000000000010', 'Andheri MIDC Corporate Park', 'commercial',
   'MIDC, Andheri East, Mumbai 400093',
   '{"cam_charges": 28000, "cam_terms": "Billed monthly with rent.", "escalation_clause": "10% every 3 years"}'::jsonb,
   6, 'office', 95000, 160000, 14.00),
  (11, '10000000-0000-4000-8000-000000000011', 'Ghatkopar Market Plaza', 'commercial',
   'M G Road, Ghatkopar West, Mumbai 400086',
   '{"cam_charges": 9000, "cam_terms": "Billed monthly with rent."}'::jsonb,
   10, 'shop', 45000, 90000, 13.00),
  (12, '10000000-0000-4000-8000-000000000012', 'Vashi Shopping Arcade', 'commercial',
   'Sector 17, Vashi, Navi Mumbai 400703',
   '{"cam_charges": 7500, "cam_terms": "Billed monthly with rent."}'::jsonb,
   8, 'shop', 38000, 70000, 13.00),
  (13, '10000000-0000-4000-8000-000000000013', 'Taloja Industrial Estate', 'industrial',
   'Taloja MIDC, Raigad 410208', '{}'::jsonb, 5, 'unit', 70000, 120000, 12.25),
  (14, '10000000-0000-4000-8000-000000000014', 'Kalyan Godown Complex', 'industrial',
   'Kalyan West, Thane 421301', '{}'::jsonb, 4, 'godown', 55000, 85000, null),
  (15, '10000000-0000-4000-8000-000000000015', 'Kandivali Shree Complex', 'residential',
   'Kandivali West, Mumbai 400067', '{}'::jsonb, 6, 'flat', 21000, 28000, null);

insert into public.properties (id, name, type, address, type_specific_fields)
select id, name, ptype, address, extras from _spec order by seq;


-- -----------------------------------------------------------------------------
-- Units. Labels follow how the building would actually be numbered — flats by
-- floor, offices by floor and wing, shops in a run — so the unit directory reads
-- like a rent roll rather than a list of ids.
-- -----------------------------------------------------------------------------
create temporary table _unit (
  seq int, property_id uuid, n int, id uuid, label text, primary key (seq, n)
);

insert into _unit (seq, property_id, n, id, label)
select s.seq, s.id, i,
       ('20000000-0000-4000-8000-' || lpad((s.seq * 100 + i)::text, 12, '0'))::uuid,
       case s.style
         when 'flat'   then 'Flat ' || (100 * ((i - 1) / 3 + 1) + ((i - 1) % 3 + 1))
         when 'office' then 'Office ' || ((i - 1) / 2 + 1) || chr(65 + ((i - 1) % 2))
         when 'shop'   then 'Shop ' || i
         when 'unit'   then 'Unit ' || chr(64 + i)
         else 'Godown ' || i
       end
from _spec s cross join generate_series(1, 12) i
where i <= s.units;

insert into public.units (id, property_id, label)
select id, property_id, label from _unit order by seq, n;


-- -----------------------------------------------------------------------------
-- Tenants. Individuals in the flats, businesses in the offices, shops, sheds and
-- godowns — which is also what makes the tenant directory worth showing: the
-- same screen holds "Kavita Deshmukh" and "Sahyadri Polymers Pvt Ltd".
-- -----------------------------------------------------------------------------
create temporary table _tenant (n int primary key, id uuid, name text, email text);

insert into _tenant (n, name, email) values
  (1,  'Kavita Deshmukh',              null),
  (2,  'Arjun Menon',                  'arjun.menon@example.test'),
  (3,  'Priyanka Bhatt',               null),
  (4,  'Sameer Kulkarni',              null),
  (5,  'Ritu Agarwal',                 'ritu.agarwal@example.test'),
  (6,  'Nitin Sawant',                 null),
  (7,  'Farhan Qureshi',               null),
  (8,  'Anjali Rane',                  null),
  (9,  'Ganesh Pawar',                 null),
  (10, 'Shalini Verma',                'shalini.v@example.test'),
  (11, 'Vivek Chandran',               null),
  (12, 'Neha Bansal',                  null),
  (13, 'Imran Shaikh',                 null),
  (14, 'Rohini Kamat',                 null),
  (15, 'Aditya Rathod',                null),
  (16, 'Sneha Pillai',                 'sneha.pillai@example.test'),
  (17, 'Manish Gokhale',               null),
  (18, 'Tanvi Joshi',                  null),
  (19, 'Harish Chauhan',               null),
  (20, 'Ayesha Merchant',              null),
  (21, 'Pravin Bhosale',               null),
  (22, 'Divya Ramachandran',           'divya.r@example.test'),
  (23, 'Kunal Vaidya',                 null),
  (24, 'Smita Kadam',                  null),
  (25, 'Zubin Irani',                  null),
  (26, 'Preeti Mahajan',               null),
  (27, 'Nikhil Barve',                 null),
  (28, 'Reshma Fernandes',             null),
  (29, 'Ashok Jadhav',                 null),
  (30, 'Leela Krishnan',               null),
  (31, 'Suresh Talwar',                null),
  (32, 'Mrunal Gaikwad',               null),
  (33, 'Faisal Ansari',                null),
  (34, 'Yamini Reddy',                 'yamini.reddy@example.test'),
  (35, 'Deven Thakkar',                null),
  (36, 'Aparna Salvi',                 null),
  (37, 'Rahul Wagh',                   null),
  (38, 'Ishita Chopra',                null),
  (39, 'Mohan Naik',                   null),
  (40, 'Sarita Dubey',                 null),
  (41, 'Trident Systems Pvt Ltd',      'accounts@trident.test'),
  (42, 'Meridian Consulting LLP',      'finance@meridian.test'),
  (43, 'Blue Orbit Media',             'billing@blueorbit.test'),
  (44, 'Sahyadri Polymers Pvt Ltd',    'accounts@sahyadri.test'),
  (45, 'Kavach Insurance Services',    null),
  (46, 'Northline Freight',            'ops@northline.test'),
  (47, 'Vertex Analytics',             'ap@vertex.test'),
  (48, 'Deccan Legal Associates',      null),
  (49, 'Rangoli Fabrics',              null),
  (50, 'Sunder Jewellers',             null),
  (51, 'Bombay Book Depot',            null),
  (52, 'Kesari Sweets',                null),
  (53, 'Urban Threads',                'hello@urbanthreads.test'),
  (54, 'Ashirwad Medical Stores',      null),
  (55, 'Mango Leaf Cafe',              null),
  (56, 'Sparkle Dry Cleaners',         null),
  (57, 'Gadgets Corner',               null),
  (58, 'Anmol Opticals',               null),
  (59, 'Sagar Electronics',            null),
  (60, 'Shree Ganesh Hardware',        null),
  (61, 'Coastline Apparel',            null),
  (62, 'Padmini Silks',                null),
  (63, 'Vasai Auto Spares',            null),
  (64, 'Tulip Home Decor',             null),
  (65, 'Everest Packaging Pvt Ltd',    'accounts@everestpack.test'),
  (66, 'Konkan Cold Storage',          null),
  (67, 'Sahyadri Steel Works',         'accounts@sahyadristeel.test'),
  (68, 'Vidyut Cables Pvt Ltd',        null),
  (69, 'Ratnagiri Agro Exports',       'finance@ratnagiriagro.test'),
  (70, 'Sanghvi Distributors',         null),
  (71, 'Mahalaxmi Warehousing',        null),
  (72, 'Prime Logistics India',        'ap@primelogistics.test');

update _tenant set id = ('30000000-0000-4000-8000-' || lpad((100 + n)::text, 12, '0'))::uuid;

/*
 * +91 then exactly ten digits, starting 99900 — the same shape as the six
 * tenants above, and a real Indian mobile number's shape.
 *
 * The first version of this produced eleven digits, which the E.164 check
 * constraint accepts (it allows 7 to 14) and formatIndianPhone silently does
 * not: it only formats a 13-character +91 number, so every one of these appeared
 * on screen as a raw +9199900000101 next to the correctly formatted 99900 00001
 * of the hand-written ones. Nothing failed; it just looked wrong, which is worse
 * in front of a client.
 */
insert into public.tenants (id, name, phone, email)
select id, name, '+9199900' || lpad((100 + n)::text, 5, '0'), email
from _tenant order by n;


-- -----------------------------------------------------------------------------
-- Tenancies.
--
-- Thirteen units are left with no lease at all, spread across the portfolio
-- rather than bunched in one building — a landlord reads a fully let book as a
-- demo, and a whole empty building as a problem.
--
-- Rent is interpolated across each property's band by floor, so the higher units
-- cost more, and rounded to the nearest 500 the way a real figure would be.
-- Start dates are staggered from 1 to 34 months back so the agreement history,
-- the expiring list and the arrears all have something to work with.
-- -----------------------------------------------------------------------------
create temporary table _lease (
  n           int primary key,
  id          uuid,
  unit_id     uuid,
  tenant_id   uuid,
  seq         int,
  ptype       public.property_type,
  rent        numeric(14, 2),
  due_day     int,
  months_in   int,
  elec        numeric,
  pay_state   text
);

insert into _lease (n, id, unit_id, tenant_id, seq, ptype, rent, due_day, months_in, elec)
select row_number() over (order by u.seq, u.n) as n,
       ('40000000-0000-4000-8000-' || lpad((u.seq * 100 + u.n)::text, 12, '0'))::uuid,
       u.id,
       null,
       u.seq,
       s.ptype,
       -- Interpolated across the band by position in the building, to the
       -- nearest 500.
       (round((s.rent_lo + (s.rent_hi - s.rent_lo) * (u.n - 1.0) / greatest(s.units - 1, 1)) / 500.0)
         * 500)::numeric(14, 2),
       -- Due day varies by building: real portfolios are not all on the 5th, and
       -- a single due day would make the follow-up list arrive in one lump.
       (case (u.seq % 4) when 0 then 1 when 1 then 5 when 2 then 10 else 15 end),
       -- How long the tenancy has been running, walked deterministically so the
       -- spread is even — and bounded by the term, so an eleven-month home
       -- agreement is never twenty months old. An active lease whose end date
       -- passed months ago is not a demo, it is a bug report.
       (1 + ((u.seq * 7 + u.n * 5) % (case when s.ptype = 'residential' then 10 else 34 end))),
       s.elec
from _unit u
join _spec s on s.seq = u.seq
-- The vacant thirteen: every seventh unit in the walk order.
where ((u.seq * 3 + u.n) % 7) <> 0;

-- Tenants in order, individuals to the flats and businesses to everything else.
with numbered as (
  select l.n,
         row_number() over (order by case when l.ptype = 'residential' then 0 else 1 end, l.n)
           as slot,
         l.ptype
  from _lease l
)
update _lease l
   set tenant_id = t.id
  from numbered nu
  join _tenant t on t.n = nu.slot
 where l.n = nu.n;

/*
 * What each tenancy looks like on the money.
 *
 * This is the part that decides whether the demo is worth showing. A portfolio
 * where everyone owes is not credible and nothing stands out; one where nobody
 * owes has an empty home screen. The split below is deliberate and roughly what
 * a well-run book looks like: about six in ten current, the rest spread across
 * the states the follow-up list is built to separate.
 */
update _lease set pay_state = case ((n * 11) % 20)
  when 0 then 'overdue'          -- nothing paid, several months back
  when 1 then 'current'
  when 2 then 'current'
  when 3 then 'part'             -- part paid, still behind
  when 4 then 'current'
  when 5 then 'current'
  when 6 then 'overdue'
  when 7 then 'current'
  when 8 then 'expected_future'  -- has given a date, not yet arrived
  when 9 then 'current'
  when 10 then 'part'
  when 11 then 'current'
  when 12 then 'expected_missed' -- gave a date and let it pass: most urgent
  when 13 then 'current'
  when 14 then 'overdue'
  when 15 then 'current'
  when 16 then 'expected_today'  -- said today
  when 17 then 'current'
  when 18 then 'credit'          -- overpaid, carrying it forward
  else 'current'
end;

-- l.rent survives in the CTE only to size the deposit. The lease itself does not
-- record what rent is worth — that left the schema with 20260822000800.
insert into public.leases
  (id, unit_id, tenant_id, due_day, deposit, electricity_rate, start_date)
select l.id, l.unit_id, l.tenant_id, l.due_day,
       -- Two months for a home, three for anything commercial or industrial,
       -- which is the usual Indian split.
       (l.rent * case when l.ptype = 'residential' then 2 else 3 end)::numeric(14, 2),
       l.elec,
       (date_trunc('month', current_date) - (l.months_in || ' months')::interval)::date
from _lease l order by l.n;


-- -----------------------------------------------------------------------------
-- Terms, so the lifecycle screens have volume as well as variety.
--
-- Roughly one in six agreements is unregistered and one in nine is inside three
-- months of expiry, which between them keep "Coming up" populated without
-- turning it into a wall.
-- -----------------------------------------------------------------------------
update public.leases lease set
  end_date = (
    select (date_trunc('month', current_date)
             - (l.months_in || ' months')::interval
             + ((case when l.ptype = 'residential' then 11 else 36 end) || ' months')::interval
             - interval '1 day')::date
    from _lease l where l.id = lease.id
  ),
  notice_period_days = (select case when l.ptype = 'residential' then 30 else 90 end
                        from _lease l where l.id = lease.id),
  lock_in_months = (select case when l.ptype = 'residential' then 11 else 36 end
                    from _lease l where l.id = lease.id),
  registration_status = (
    select case
      when (l.n % 6) = 0 then 'pending'::public.registration_status
      when l.ptype = 'residential' and (l.n % 3) = 1 then 'not_required'::public.registration_status
      else 'registered'::public.registration_status
    end from _lease l where l.id = lease.id
  ),
  registration_number = (
    select case when (l.n % 6) = 0 then null
                else 'MH-' || upper(left(replace(s.name, ' ', ''), 3)) || '-2026-'
                     || lpad((100000 + l.n * 137)::text, 6, '0')
           end
    from _lease l join _spec s on s.seq = l.seq where l.id = lease.id
  ),
  stamp_duty_paid_by = 'tenant',
  utilities_paid_by = 'tenant'
where lease.id in (select id from _lease);

-- Two tenants have served notice, so the unit list shows "On notice" and the
-- Coming up list shows the date the unit actually comes free.
update public.leases set notice_given_on = current_date - 9
 where id = (select id from _lease where ptype = 'residential' order by n limit 1);
update public.leases set notice_given_on = current_date - 21
 where id = (select id from _lease where ptype = 'commercial' order by n desc limit 1);

-- Units out of circulation for a reason, which is a stored state overriding the
-- derived one — and one of the easier things to get asked about in a demo.
update public.units set availability = 'under_maintenance',
       availability_note = 'Lift shaft work, back in three weeks'
 where id = (select u.id from _unit u where u.seq = 7 and u.n = 9);
update public.units set availability = 'reserved',
       availability_note = 'Held for an existing tenant expanding next door'
 where id = (select u.id from _unit u where u.seq = 11 and u.n = 7);


-- -----------------------------------------------------------------------------
-- Rent reminders for every whole month the tenancy has run, capped at twelve
-- so a three-year agreement does not put 36 rows behind one lease page.
-- -----------------------------------------------------------------------------
insert into public.rent_periods (lease_id, period_start, period_end, due_date, settled_at)
select l.id,
       (date_trunc('month', current_date) - (m.n || ' months')::interval)::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '1 month' - interval '1 day')::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + ((l.due_day - 1) || ' days')::interval)::date,
        case when m.n > case l.pay_state
                          when 'current' then 0
                          when 'credit' then 0
                          when 'overdue' then 3
                          else 2
                        end
             then (date_trunc('month', current_date) - m.n * interval '1 month' + l.due_day * interval '1 day')
                  at time zone 'Asia/Kolkata' end
from _lease l
cross join generate_series(1, 12) as m(n)
where m.n <= least(l.months_in, 12);


-- -----------------------------------------------------------------------------
-- Recurring charges on the commercial buildings, and the lines already raised.
--
-- Inserted directly rather than by running generation, for the same reason as
-- above: the seed stays one deterministic pass.
-- -----------------------------------------------------------------------------
insert into public.lease_charges (id, lease_id, name, category, amount, start_month)
select ('50000000-0000-4000-8000-' || lpad((100 + l.n)::text, 12, '0'))::uuid,
       l.id, 'CAM', 'cam',
       ((s.extras ->> 'cam_charges')::numeric)::numeric(14, 2),
       (date_trunc('month', current_date) - (least(l.months_in, 12) || ' months')::interval)::date
from _lease l
join _spec s on s.seq = l.seq
where s.extras ? 'cam_charges';

insert into public.lease_charges (id, lease_id, name, category, amount, start_month)
select ('50000000-0000-4000-8000-' || lpad((300 + l.n)::text, 12, '0'))::uuid,
       l.id, 'Parking', 'parking', 6000,
       (date_trunc('month', current_date) - (least(l.months_in, 12) || ' months')::interval)::date
from _lease l
where l.ptype = 'commercial' and (l.n % 3) = 0;

insert into public.rent_dues
  (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
select rp.lease_id, rp.period_start, rp.period_end, rp.due_date, lc.amount, 'charge', lc.name, lc.id
from public.lease_charges lc
join public.rent_periods rp on rp.lease_id = lc.lease_id
where lc.lease_id in (select id from _lease)
  and rp.period_start >= lc.start_month
on conflict (lease_id, period_start, lease_charge_id) where lease_charge_id is not null
do nothing;

-- A handful of one-off charges, the kind that actually turn up: a repair, a
-- society fee, a fit-out levy.
insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind, label)
select rp.lease_id, rp.period_start, rp.period_end, rp.due_date,
       (case (l.n % 3) when 0 then 4500 when 1 then 12000 else 7500 end)::numeric(14, 2),
       'charge',
       (case (l.n % 3) when 0 then 'Society transfer fee'
                       when 1 then 'Plumbing repair'
                       else 'Signage fee' end)
from _lease l
join public.rent_periods rp
  on rp.lease_id = l.id
 and rp.period_start = (date_trunc('month', current_date) - interval '1 month')::date
where (l.n % 9) = 4;


-- -----------------------------------------------------------------------------
-- Meter readings on the sub-metered tenancies, for the last three whole months.
-- The trigger raises the electricity line itself — the only way it happens in
-- the running system, so the seed should not do it by hand either.
-- -----------------------------------------------------------------------------
insert into public.electricity_readings
  (lease_id, period_start, period_end, opening_reading, closing_reading, rate_per_unit)
select l.id,
       (date_trunc('month', current_date) - (m.n || ' months')::interval)::date,
       (date_trunc('month', current_date) - (m.n || ' months')::interval
         + interval '1 month' - interval '1 day')::date,
       -- A continuous meter, with consumption scaled to the kind of premises.
       (2000 + l.n * 37 + (4 - m.n) * (case when l.ptype = 'residential' then 140 else 620 end))::numeric,
       (2000 + l.n * 37 + (5 - m.n) * (case when l.ptype = 'residential' then 140 else 620 end))::numeric,
       l.elec
from _lease l
cross join generate_series(1, 3) as m(n)
where l.elec is not null and l.months_in >= 3;


-- -----------------------------------------------------------------------------
-- Deposits. Most were taken in full at the start; a few are short, one has had a
-- deduction against it, and a couple were never recorded at all — which is what
-- an imported book looks like, and what the deposit panel exists to surface.
-- -----------------------------------------------------------------------------
insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode, reason)
select l.id, 'received',
       case when (l.n % 11) = 3
            then round(lease.deposit * 0.6 / 1000) * 1000      -- short
            else lease.deposit end,
       greatest(
         (date_trunc('month', current_date) - (l.months_in || ' months')::interval)::date - 2,
         current_date - 1000),
       case (l.n % 3) when 0 then 'Bank transfer' when 1 then 'UPI' else 'Cheque' end,
       null
from _lease l
join public.leases lease on lease.id = l.id
where (l.n % 13) <> 5;   -- these ones have nothing on file

insert into public.deposit_entries (lease_id, kind, amount, occurred_on, mode, reason)
select l.id, 'deduction', 18000, current_date - 15, null, 'Repainting after handover'
from _lease l where (l.n % 23) = 7;


-- -----------------------------------------------------------------------------
-- Other people on the agreements — a guarantor on some homes, an accounts
-- contact on the businesses.
-- -----------------------------------------------------------------------------
insert into public.lease_parties (lease_id, role, name, phone, id_proof_type)
select l.id, 'guarantor',
       (array['Ramesh', 'Sunita', 'Devendra', 'Asha', 'Prakash', 'Vandana'])[1 + (l.n % 6)]
         || ' ' || split_part(t.name, ' ', 2),
       '+9199900' || lpad((500 + l.n)::text, 5, '0'),
       'Aadhaar'
from _lease l
join public.tenants t on t.id = l.tenant_id
where l.ptype = 'residential' and (l.n % 4) = 1;

insert into public.lease_parties (lease_id, role, name, phone, id_proof_type)
select l.id, 'authorized_contact',
       (array['Vikram Shah', 'Anita Rao', 'Suhas Kelkar', 'Nadia Contractor'])[1 + (l.n % 4)],
       '+9199900' || lpad((700 + l.n)::text, 5, '0'),
       null
from _lease l
where l.ptype <> 'residential' and (l.n % 3) = 0;


-- -----------------------------------------------------------------------------
-- Payments cover electricity and charges only. Rent follow-up is determined
-- separately by the ticks above.
-- -----------------------------------------------------------------------------
create temporary table _owed as
select l.n, l.id, l.pay_state,
       coalesce(sum(rd.amount), 0) as due,
       coalesce(sum(rd.amount) filter (
         where rd.period_start < date_trunc('month', current_date) - interval '2 months'), 0) as before_two,
       coalesce(sum(rd.amount) filter (
         where rd.period_start < date_trunc('month', current_date) - interval '3 months'), 0) as before_three
from _lease l
left join public.rent_dues rd on rd.lease_id = l.id
group by l.n, l.id, l.pay_state;

-- Up to date: the whole balance, in two instalments so the payment history is
-- not a single line.
insert into public.payments (lease_id, amount, paid_date, mode)
select o.id, round(o.due * 0.6, 2), current_date - 38,
       case (o.n % 3) when 0 then 'Bank transfer' when 1 then 'UPI' else 'Cheque' end
from _owed o where o.pay_state in ('current', 'expected_future') and round(o.due * 0.6, 2) > 0;

insert into public.payments (lease_id, amount, paid_date, mode)
select o.id, o.due - round(o.due * 0.6, 2), current_date - 6, 'UPI'
from _owed o where o.pay_state in ('current', 'expected_future') and o.due > round(o.due * 0.6, 2);

/*
 * Behind, but by a believable amount.
 *
 * The first version of this paid a fixed FRACTION of everything ever billed,
 * which on a tenancy twelve months in left three quarters of a year outstanding
 * — one Lower Parel office showed 18.88 lakh, 271 days late. Nobody lets that
 * happen, and a client looking at a demo notices immediately.
 *
 * So arrears are expressed in MONTHS instead: everything is paid up to a point,
 * and then it stops. Two or three months behind is what a real book carries and
 * what the follow-up list is for.
 */
insert into public.payments (lease_id, amount, paid_date, mode)
select o.id, o.before_two, current_date - 24, 'UPI'
from _owed o
where o.pay_state in ('part', 'expected_today', 'expected_missed')
  and o.before_two > 0;

insert into public.payments (lease_id, amount, paid_date, mode)
select o.id, o.before_three, current_date - 71,
       case (o.n % 3) when 0 then 'Cash' when 1 then 'Cheque' else 'UPI' end
from _owed o
where o.pay_state = 'overdue' and o.before_three > 0;

-- Overpaid, carrying a credit forward.
insert into public.payments (lease_id, amount, paid_date, mode)
select o.id, o.due + 2500, current_date - 11, 'Bank transfer'
from _owed o where o.pay_state = 'credit' and o.due > 0;

/*
 * Expected payment dates, set last.
 *
 * They have to come after the payments: settling a balance fires a trigger that
 * resolves the expected date and clears it, so setting these first would leave
 * some of them silently gone. In the app these are only ever set through the Log
 * payment flow (Section 7.2) — writing them directly is a seeding shortcut, not
 * a second way in.
 */
update public.leases lease set expected_payment_date = current_date + 3
 where lease.id in (select id from _owed where pay_state = 'expected_future');

update public.leases lease set expected_payment_date = current_date
 where lease.id in (select id from _owed where pay_state = 'expected_today');

update public.leases lease set expected_payment_date = current_date - ((lease.due_day % 5) + 2)
 where lease.id in (select id from _owed where pay_state = 'expected_missed');


-- -----------------------------------------------------------------------------
-- Two agreements that have already been renewed once, so the history panel on
-- the lease page has something in it and the demo can show that arrears stay
-- with the term that incurred them.
--
-- Done through renew_lease() rather than by writing the rows, because that is
-- the only path the running system has and the only one that keeps
-- leases_one_active_per_unit satisfied.
-- -----------------------------------------------------------------------------
declare
  r record;
begin
  for r in
    select l.id, lease.end_date
    from _lease l
    join public.leases lease on lease.id = l.id
    where l.months_in >= 14 and l.pay_state = 'current'
    order by l.n
    limit 2
  loop
    perform public.renew_lease(
      r.id,
      (date_trunc('month', current_date) - interval '2 months')::date,
      (date_trunc('month', current_date) + interval '9 months' - interval '1 day')::date
    );
  end loop;
end;


drop table _owed;
drop table _lease;
drop table _tenant;
drop table _unit;
drop table _spec;

end;
$demo$;


-- -----------------------------------------------------------------------------
-- What you should see once `npm run seed:local` has created the accounts.
--
-- Exact figures move with the day you run this — the whole seed is relative to
-- current_date — but the shape holds:
--
--   15 properties · 91 units · 78 tenants · 77 live agreements · 14 units empty
--
--   Owner / Accountant   Follow up today includes tenants with rent months
--                        due, electricity and charges due, or both.
--     the six named tenancies below are the ones built to demonstrate a
--     specific state, and they sit among the rest rather than apart from it
--
--   Coming up            around 15 agreements not registered, 9 expiring inside
--                        60 days, 2 notice periods running out
--
--   Nikhil (manager)     the five residential buildings — Andheri Residency,
--                        Powai, Chembur, Borivali, Malad
--   Farah  (manager)     the commercial and industrial ones — BKC, Bhiwandi,
--                        Lower Parel, Ghatkopar, Taloja
--     four properties are assigned to neither, so opening a manager's session
--     and seeing them vanish is the fastest way to show what RLS is doing
--
-- The six deliberately constructed states, all in Andheri / BKC / Bhiwandi:
--
--   Deepa Nair           most urgent — expected date missed four days ago
--   Anil Sharma          overdue, nothing paid, and a one-off charge on top
--   Meera Iyer           part paid, and her deposit is short: 56,000 agreed,
--                        40,000 ever received
--   Sunrise Traders      expected today, part paid, CAM and parking on the bill
--   Rakesh Patel         fully paid — correctly ABSENT from the follow-up list
--   Konkan Logistics     two rent months due; no electricity or charges owed
--
-- Worth knowing before a demo:
--   * No documents are seeded. Every Drive link would be dead, which is worse
--     than an empty panel — upload one live instead, it demos better.
--   * Two agreements have already been renewed once, so the history panel on
--     those lease pages has something in it.
-- -----------------------------------------------------------------------------
