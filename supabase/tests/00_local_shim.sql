-- =============================================================================
-- 00_local_shim.sql
--
-- FOR LOCAL TESTING AGAINST A PLAIN POSTGRES ONLY. Do not run this on Supabase —
-- Supabase already provides the auth schema, auth.uid() and the anon /
-- authenticated / service_role roles for real.
--
-- It recreates just enough of the Supabase environment for the migrations and
-- the test suite to run: the auth.users table the profiles FK points at,
-- auth.uid() reading the same request.jwt.claim.sub GUC that PostgREST sets, and
-- the three request roles so that `set role authenticated` genuinely exercises
-- RLS (RLS is bypassed for a table owner, so the tests must not run as postgres).
-- =============================================================================

create extension if not exists "pgcrypto";

create schema if not exists auth;

create table if not exists auth.users (
  id         uuid primary key default gen_random_uuid(),
  email      text unique,
  phone      text unique,
  created_at timestamptz not null default now()
);

-- Mirrors Supabase's implementation: reads the JWT sub claim from the GUC that
-- PostgREST sets per request, tolerating its absence.
create or replace function auth.uid()
returns uuid
language sql
stable
as $$
  select nullif(
    coalesce(
      nullif(current_setting('request.jwt.claim.sub', true), ''),
      nullif(
        coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb ->> 'sub',
        ''
      )
    ),
    ''
  )::uuid;
$$;

create or replace function auth.role()
returns text
language sql
stable
as $$
  select coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), current_user::text);
$$;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin noinherit bypassrls;
  end if;
end $$;

grant usage on schema auth to anon, authenticated, service_role;
