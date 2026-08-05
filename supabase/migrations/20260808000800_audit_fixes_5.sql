-- =============================================================================
-- 20260808000800_audit_fixes_5.sql
--
-- Three findings from the 9 August full-app audit that live in the database.
-- The fourth in that audit's S1/S2 list — the electricity constraint missing its
-- NOT VALID — is fixed in 20260808000400 itself, since nothing has deployed yet
-- and a migration that aborts the deploy is better repaired than layered over.
--
-- 1. A3  A renewed agreement's final month cannot be healed by catch-up, and
--        the health banner cannot see it either.
-- 2. A6  Renewal resurrects charges that had already ended by date.
-- 3. A8  Default privileges for TABLES were never revoked, so a table created
--        without explicit grants ships readable and writable by anon.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The renewal branch has to reach back as far as catch-up does.
--
-- 20260808000700 narrowed generation to `status = 'active'`, or ended-and-renewed
-- while `end_date >= v_this_month`. That closes the early-renewal gap correctly
-- for the month it happens in, and then loses it.
--
-- The moment the calendar rolls past the end month, the agreement drops out of
-- the cursor entirely. So if the nightly job misses the night a renewed term
-- ends — an outage, a failed run, pg_cron not yet enabled — that month is
-- unbillable for ever: catch-up cannot reach it because the lease is not in the
-- cursor to begin with, `p_from` cannot reach it for the same reason, and
-- rent_generation_health carries the identical filter, so the owner's banner
-- says nothing is wrong.
--
-- The window is bounded by the same look-back generation already uses, so the
-- branch stays as narrow as it was for live billing and merely stops
-- disappearing behind it. A month still has to pass the per-period liveness test
-- and the anchor, both unchanged, so nothing that was refused before is billed
-- now — this only puts the row back in front of them.
--
-- Twelve months rather than the three-month default: the default is a parameter
-- and a longer catch-up is exactly the case that needs to reach these leases,
-- and an agreement whose term ended over a year ago has no unbilled month left
-- that anybody wants raised silently.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old text;
  v_new text;
  v_narrow constant text :=
    E'    where l.status = \'active\'\n'
    || E'       or (l.status = \'ended\'\n'
    || E'           and l.renewal_status = \'renewed\'\n'
    || E'           and l.end_date >= v_this_month)';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_narrow in v_old) = 0 then
    raise exception 'generate_rent_dues: the renewal branch was not found — refusing to guess';
  end if;

  v_new := replace(
    v_old, v_narrow,
    E'    where l.status = \'active\'\n'
    || E'       or (l.status = \'ended\'\n'
    || E'           and l.renewal_status = \'renewed\'\n'
    || E'           and l.end_date >= (v_this_month - interval \'12 months\')::date)'
  );
  execute v_new;
end
$gen$;

do $health$
declare
  v_old text;
  v_new text;
  v_narrow constant text :=
    '(l.status = ''active'' or (l.status = ''ended'' and l.renewal_status = ''renewed'' and l.end_date >= v_month))';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position(v_narrow in v_old) = 0 then
    raise exception 'rent_generation_health: the renewal branch was not found';
  end if;

  -- Identical bound, for the identical reason it has been identical twice
  -- before: a banner that cannot see what generation can raise is the BUG-004
  -- symptom, and a banner that CAN see what generation refuses is its mirror.
  v_new := replace(
    v_old, v_narrow,
    '(l.status = ''active'' or (l.status = ''ended'' and l.renewal_status = ''renewed'' and l.end_date >= (v_month - interval ''12 months'')::date))'
  );
  execute v_new;
end
$health$;


-- -----------------------------------------------------------------------------
-- 2. A renewal must not resurrect a charge that had already finished.
--
-- renew_lease copies every ACTIVE charge rule onto the new agreement and writes
-- `end_month = null` for all of them. `active` and `end_month` are different
-- things: `active` is a switch somebody flips, `end_month` is a date the charge
-- was always going to stop on. A fit-out recovery billed January to June is
-- still `active = true` in September — nobody goes back to untick it, because it
-- had already stopped on its own.
--
-- Renew that agreement and the recovery starts again, with no end date at all,
-- billing for ever. It is not visible on the charges panel as anything unusual;
-- it looks exactly like a rule somebody meant to create.
--
-- The distinction is whether the charge stopped BEFORE the agreement did.
--
-- That is the whole rule, and it took a failing test to find it. My first
-- attempt simply refused to copy any charge whose end_month had passed, which
-- broke `charges are carried across` in 05_lifecycle_test — and the test was
-- right. Its CAM rule ends in the old term's final month, and the comment beside
-- it says why: it is bounded to the agreement so the test's arrears arithmetic
-- stays clean. A charge bounded BY the agreement is not a charge that finished
-- on its own; renewing the agreement should carry it.
--
--   end_month >= the old term's final month  the agreement was the bound. Carry
--                                            it, and drop an end date that is
--                                            now in the past.
--   end_month <  the old term's final month  it finished under its own terms
--                                            while the tenancy carried on.
--                                            Fit-out recovery, Jan to June, on
--                                            a lease running to December. Do
--                                            not restart it.
--
-- A charge whose end_month is genuinely in the future keeps it, rather than
-- having it discarded as before — one that was always going to stop in December
-- should still stop in December on the new agreement.
do $renew$
declare
  v_old text;
  v_new text;
  v_copy constant text :=
    E'    select v_new_id, lc.name, lc.category, lc.amount, v_month, null, true, lc.note, auth.uid()\n'
    || E'    from public.lease_charges lc\n'
    || E'    where lc.lease_id = old_lease.id and lc.active;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'renew_lease';

  if position(v_copy in v_old) = 0 then
    raise exception 'renew_lease: the charge copy was not found — refusing to guess';
  end if;

  v_new := replace(
    v_old, v_copy,
    E'    select v_new_id, lc.name, lc.category, lc.amount, v_month,\n'
    || E'           -- An end date already behind the new term is meaningless; one\n'
    || E'           -- ahead of it is a decision worth keeping.\n'
    || E'           case when lc.end_month > v_month then lc.end_month else null end,\n'
    || E'           true, lc.note, auth.uid()\n'
    || E'    from public.lease_charges lc\n'
    || E'    where lc.lease_id = old_lease.id\n'
    || E'      and lc.active\n'
    || E'      -- Carried when the AGREEMENT was the bound; not when the charge\n'
    || E'      -- finished under its own terms while the tenancy carried on.\n'
    || E'      and (\n'
    || E'        lc.end_month is null\n'
    || E'        or old_lease.end_date is null\n'
    || E'        or lc.end_month >= date_trunc(\'month\', old_lease.end_date)::date\n'
    || E'      );'
  );
  execute v_new;
end
$renew$;


-- -----------------------------------------------------------------------------
-- 3. A table created without explicit grants must not ship open.
--
-- 20260803000300 revoked the default privileges for FUNCTIONS and 20260808000700
-- extended that to anon and authenticated. Neither touched TABLES. On hosted
-- Supabase the default ACL grants all table privileges to anon and
-- authenticated, so any table added without its own grants and policies is
-- readable and writable by an unauthenticated caller.
--
-- public.expected_date_horizon_cleared, created conditionally by 20260808000600
-- to record dates it was about to clear, is exactly that table: no RLS, no
-- policies, no revokes. Its contents are dull — a lease id and a date — but the
-- WRITE is not, and the general case is worse than this instance. Every existing
-- table is protected by RLS and explicit policies; this is about the next one
-- somebody adds.
--
-- Both halves: the default for future tables, and the one table that already
-- slipped through.
-- -----------------------------------------------------------------------------
do $tables$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'alter default privileges in schema public revoke all on tables from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'alter default privileges in schema public revoke all on tables from authenticated';
  end if;

  if to_regclass('public.expected_date_horizon_cleared') is not null then
    execute 'alter table public.expected_date_horizon_cleared enable row level security';
    -- No policies at all, deliberately. RLS with no policy denies everything to
    -- everyone except the owner and service_role, which is precisely right for a
    -- record only an operator reading the database ever needs.
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute 'revoke all on public.expected_date_horizon_cleared from anon';
    end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute 'revoke all on public.expected_date_horizon_cleared from authenticated';
    end if;
  end if;
end
$tables$;
