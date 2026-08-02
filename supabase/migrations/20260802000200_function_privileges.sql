-- =============================================================================
-- 20260802000100_function_privileges.sql
-- Takes EXECUTE away from PUBLIC across the schema, then grants it back by name.
--
-- -----------------------------------------------------------------------------
-- What was wrong
--
-- Postgres grants EXECUTE on every new function to PUBLIC by default, and `anon`
-- inherits PUBLIC. The first RLS migration knew this and dealt with it — but it
-- dealt with it as a point-in-time statement:
--
--     revoke all on all functions in schema public from anon;
--
-- That has two problems. It revokes from `anon` while the grant is actually held
-- by PUBLIC, so it does not remove the privilege at all; and even if it had, it
-- covers only the functions that existed the moment it ran. Every migration
-- since has added functions that arrived with PUBLIC EXECUTE and kept it.
--
-- Audited before writing this, and 17 of the 20 SECURITY DEFINER functions in
-- the schema were executable by `anon`, including the four id-set helpers added
-- for the RLS rewrite and every trigger function. Only the three job functions,
-- which revoke PUBLIC explicitly, were closed.
--
-- -----------------------------------------------------------------------------
-- Was anything actually exposed
--
-- No, as far as I can determine, and the reason is worth writing down rather
-- than trusting. Every one of those functions resolves the caller through
-- auth.uid(), which is NULL for anon: current_app_role() returns NULL,
-- is_owner_admin() and has_portfolio_wide_read() return false, can_access_*()
-- falls through to `else false`, and the id-set helpers return no rows. The
-- trigger functions cannot be called directly at all — Postgres refuses.
--
-- So this is defence in depth rather than a fix for a live hole. It is still
-- worth doing: the next function somebody adds should not be anon-callable by
-- default, and "it happens to return nothing" is a weaker guarantee than "it
-- cannot be called".
--
-- -----------------------------------------------------------------------------
-- Why it is written this way
--
-- Revoke everything from PUBLIC in one sweep, then grant back a named list. A
-- sweep is the only form that cannot be outrun by a function added later in the
-- same migration set, and an explicit allow-list means adding a function does
-- not silently expose it — it stays unreachable until somebody names it here.
--
-- 02_rls_test.sql now asserts that `anon` can execute nothing in this schema, so
-- a future migration that reopens the door fails the suite rather than shipping.
-- =============================================================================

do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as signature
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
  loop
    execute format('revoke all on function %s from public', fn.signature);

    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', fn.signature);
    end if;
  end loop;
end $$;


-- -----------------------------------------------------------------------------
-- The allow-list.
--
-- Two kinds of function are deliberately absent and must stay absent:
--
--   the scheduled jobs      generate_rent_dues, resolve_expected_payment_dates
--                           are callable only by the database owner, which is
--                           what pg_cron runs as (see 20260730000300).
--
--   the trigger bodies      audit_write, enforce_lease_update_column_scope,
--                           resolve_expected_date_on_payment, sync_electricity_due,
--                           raise_new_charge_first_month, raise_charge_for_month.
--                           These are consequences of a write, not operations a
--                           client asks for. raise_charge_for_month in particular
--                           writes rent_dues as SECURITY DEFINER.
-- -----------------------------------------------------------------------------
do $$
declare
  allowed text[] := array[
    -- Who am I, and what may I reach. Safe to expose: each answers only about
    -- the calling user, and returns nothing without a session.
    'public.my_role()',
    'public.current_app_role()',
    'public.is_owner_admin()',
    'public.has_portfolio_wide_read()',
    'public.can_access_property(uuid)',
    'public.can_access_unit(uuid)',
    'public.can_access_lease(uuid)',
    'public.can_access_tenant(uuid)',
    'public.my_property_ids()',
    'public.my_unit_ids()',
    'public.my_lease_ids()',
    'public.my_leased_tenant_ids()',

    -- The app's read path. All SECURITY INVOKER, so RLS scopes them.
    'public.get_lease_balance(uuid, date)',
    'public.get_follow_up_today(date)',
    'public.get_tenant_directory()',
    'public.get_unit_directory(uuid)',
    'public.get_expiring_soon(integer, date)',
    'public.get_lease_deposit(uuid)',
    'public.get_lease_page(uuid, integer, integer, integer)',
    'public.get_tenant_page(uuid)',

    -- Pure jsonb arithmetic used inside get_lease_page(). It reads no table and
    -- can leak nothing; it is here only because get_lease_page is SECURITY
    -- INVOKER, so everything it calls must be callable by the caller too.
    'public.jsonb_tail(jsonb, integer)',

    -- The two write paths that have to be one transaction.
    'public.set_property_assignments(uuid, uuid[])',
    'public.renew_lease(uuid, date, date, numeric, integer, boolean, boolean)'
  ];
  sig text;
begin
  foreach sig in array allowed loop
    -- Skipped rather than failed if absent, so this migration stays runnable
    -- against a database where a later migration has changed a signature.
    if to_regprocedure(sig) is null then
      raise warning 'function privileges: % not found, skipping', sig;
      continue;
    end if;

    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('grant execute on function %s to authenticated', sig);
    end if;
    if exists (select 1 from pg_roles where rolname = 'service_role') then
      execute format('grant execute on function %s to service_role', sig);
    end if;
  end loop;
end $$;
