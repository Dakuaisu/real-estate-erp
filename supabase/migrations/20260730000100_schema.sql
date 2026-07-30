-- =============================================================================
-- 20260730000100_schema.sql
-- Real Estate ERP — core schema (Build Spec Section 5)
--
-- Conventions:
--   * uuid primary keys, generated with gen_random_uuid()
--   * timestamptz for all timestamps
--   * numeric(14,2) for money (INR; no floating point)
--   * NO stored status column on rent_dues — coverage is always derived by the
--     FIFO function in Section 6 (see 20260730000300_functions.sql)
-- =============================================================================

create extension if not exists "pgcrypto";

-- -----------------------------------------------------------------------------
-- Enums
-- -----------------------------------------------------------------------------
do $$ begin
  create type app_role as enum ('owner_admin', 'accountant', 'property_manager');
exception when duplicate_object then null; end $$;

do $$ begin
  create type property_type as enum ('residential', 'commercial', 'industrial');
exception when duplicate_object then null; end $$;

do $$ begin
  create type lease_status as enum ('active', 'ended');
exception when duplicate_object then null; end $$;

do $$ begin
  create type expected_payment_outcome as enum ('kept', 'missed');
exception when duplicate_object then null; end $$;

do $$ begin
  create type document_entity_type as enum ('property', 'tenant');
exception when duplicate_object then null; end $$;


-- -----------------------------------------------------------------------------
-- profiles — one row per Supabase Auth user (Section 4)
-- -----------------------------------------------------------------------------
create table if not exists public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  role       app_role not null,
  name       text not null,
  phone      text,
  email      text,
  created_at timestamptz not null default now()
);

comment on table public.profiles is
  'One row per auth user. `role` is the sole source of truth for authorization; RLS reads it via public.current_app_role().';


-- -----------------------------------------------------------------------------
-- properties
-- -----------------------------------------------------------------------------
create table if not exists public.properties (
  id                   uuid primary key default gen_random_uuid(),
  name                 text not null,
  type                 property_type not null,
  address              text,
  -- type_specific_fields: free-form per-type extras, e.g. for commercial:
  --   { "cam_charges": 12000, "cam_terms": "...", "escalation_clause": "10% every 3 years" }
  type_specific_fields jsonb not null default '{}'::jsonb,
  drive_folder_id      text,
  created_at           timestamptz not null default now()
);

create index if not exists properties_name_idx on public.properties (name);


-- -----------------------------------------------------------------------------
-- units
-- -----------------------------------------------------------------------------
create table if not exists public.units (
  id          uuid primary key default gen_random_uuid(),
  property_id uuid not null references public.properties (id) on delete cascade,
  label       text not null,
  created_at  timestamptz not null default now()
);

create index if not exists units_property_id_idx on public.units (property_id);


-- -----------------------------------------------------------------------------
-- tenants
-- -----------------------------------------------------------------------------
create table if not exists public.tenants (
  id              uuid primary key default gen_random_uuid(),
  name            text not null,
  -- E.164, WhatsApp-reachable. Stored WITH the leading '+'; the wa.me link
  -- builder strips it (Section 7.5).
  phone           text not null,
  email           text,
  drive_folder_id text,
  created_at      timestamptz not null default now(),
  constraint tenants_phone_e164_chk check (phone ~ '^\+[1-9][0-9]{7,14}$')
);

create index if not exists tenants_name_idx on public.tenants (name);
create index if not exists tenants_phone_idx on public.tenants (phone);


-- -----------------------------------------------------------------------------
-- leases
-- -----------------------------------------------------------------------------
create table if not exists public.leases (
  id                    uuid primary key default gen_random_uuid(),
  unit_id               uuid not null references public.units (id) on delete restrict,
  tenant_id             uuid not null references public.tenants (id) on delete restrict,
  rent_amount           numeric(14, 2) not null check (rent_amount >= 0),
  due_day               int not null check (due_day between 1 and 31),
  escalation_terms      jsonb,
  deposit               numeric(14, 2) check (deposit >= 0),
  -- The single "when will they pay the rest" field (Section 7.2).
  -- Set ONLY as part of the log-payment flow; cleared when the balance clears
  -- or when the nightly resolution job logs the outcome (Section 7.4).
  expected_payment_date date,
  status                lease_status not null default 'active',
  created_at            timestamptz not null default now()
);

create index if not exists leases_unit_id_idx on public.leases (unit_id);
create index if not exists leases_tenant_id_idx on public.leases (tenant_id);
create index if not exists leases_status_idx on public.leases (status);
create index if not exists leases_expected_payment_date_idx
  on public.leases (expected_payment_date)
  where expected_payment_date is not null;


-- -----------------------------------------------------------------------------
-- rent_dues — one row per rent period per lease
-- Deliberately has no status column: see Section 5 note + Section 6.
-- `amount` is snapshotted from leases.rent_amount at generation time so a later
-- escalation never retroactively changes an already-generated period.
-- -----------------------------------------------------------------------------
create table if not exists public.rent_dues (
  id           uuid primary key default gen_random_uuid(),
  lease_id     uuid not null references public.leases (id) on delete cascade,
  period_start date not null,
  period_end   date not null,
  due_date     date not null,
  amount       numeric(14, 2) not null check (amount >= 0),
  created_at   timestamptz not null default now(),
  constraint rent_dues_period_chk check (period_end >= period_start),
  -- Makes rent-due generation idempotent (safe to re-run the cron job).
  constraint rent_dues_lease_period_uk unique (lease_id, period_start)
);

create index if not exists rent_dues_lease_due_date_idx
  on public.rent_dues (lease_id, due_date, period_start, id);


-- -----------------------------------------------------------------------------
-- payments — recorded against the LEASE, never against a specific rent_due.
-- FIFO allocation (Section 6) decides which period(s) a payment covers.
-- -----------------------------------------------------------------------------
create table if not exists public.payments (
  id         uuid primary key default gen_random_uuid(),
  lease_id   uuid not null references public.leases (id) on delete cascade,
  amount     numeric(14, 2) not null check (amount > 0),
  paid_date  date not null,
  mode       text not null,
  -- Nullable so that (a) DB-level test fixtures and (b) any future historical
  -- import do not require a matching auth user. Client inserts are forced to
  -- set this to auth.uid() by the RLS insert policy.
  logged_by  uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);

create index if not exists payments_lease_paid_date_idx
  on public.payments (lease_id, paid_date, id);


-- -----------------------------------------------------------------------------
-- expected_payment_history — append-only outcome log (Section 5 / 7.4).
-- Never written directly by a user: rows appear as a side effect of the balance
-- clearing (trigger) or the nightly resolution job.
-- -----------------------------------------------------------------------------
create table if not exists public.expected_payment_history (
  id              uuid primary key default gen_random_uuid(),
  lease_id        uuid not null references public.leases (id) on delete cascade,
  tenant_id       uuid not null references public.tenants (id) on delete restrict,
  expected_date   date not null,
  balance_at_time numeric(14, 2) not null,
  outcome         expected_payment_outcome not null,
  resolved_at     timestamptz not null default now()
);

create index if not exists expected_payment_history_lease_idx
  on public.expected_payment_history (lease_id, resolved_at desc);


-- -----------------------------------------------------------------------------
-- documents — index of files stored in Google Drive (Section 7.6 / 8)
-- -----------------------------------------------------------------------------
create table if not exists public.documents (
  id            uuid primary key default gen_random_uuid(),
  entity_type   document_entity_type not null,
  entity_id     uuid not null,
  drive_file_id text not null,
  file_name     text not null,
  uploaded_by   uuid references public.profiles (id) on delete set null,
  uploaded_at   timestamptz not null default now()
);

create index if not exists documents_entity_idx
  on public.documents (entity_type, entity_id, uploaded_at desc);


-- -----------------------------------------------------------------------------
-- property_assignments — which properties a property_manager may see.
-- Property managers must NOT be able to read this table (Section 4).
-- -----------------------------------------------------------------------------
create table if not exists public.property_assignments (
  user_id     uuid not null references public.profiles (id) on delete cascade,
  property_id uuid not null references public.properties (id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (user_id, property_id)
);

create index if not exists property_assignments_property_idx
  on public.property_assignments (property_id);


-- -----------------------------------------------------------------------------
-- audit_log — populated by triggers only (Section 7.8)
-- `actor` is nullable because system actions (pg_cron rent-due generation,
-- nightly expected-date resolution) have no authenticated user.
-- -----------------------------------------------------------------------------
create table if not exists public.audit_log (
  id         uuid primary key default gen_random_uuid(),
  actor      uuid references public.profiles (id) on delete set null,
  action     text not null,
  entity     text not null,
  entity_id  uuid,
  before     jsonb,
  after      jsonb,
  created_at timestamptz not null default now()
);

create index if not exists audit_log_entity_idx on public.audit_log (entity, entity_id, created_at desc);
create index if not exists audit_log_created_at_idx on public.audit_log (created_at desc);
