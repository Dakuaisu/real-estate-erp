-- =============================================================================
-- 20260808000700_audit_fixes_4.sql
--
-- The fourth pass, and every defect in it was created by the third. That is the
-- second time running, so the pattern is worth stating plainly rather than
-- apologised for again:
--
--   Each fix has been verified against the reproduction it was written for and
--   against the suite. Neither of those asks what ELSE flows through the code
--   path being widened. Three times now the answer has been "the ordinary
--   nightly path", and three times the fix has cost more than the bug.
--
-- So this migration does not add a mechanism. It REMOVES two, and narrows a
-- third to the single case it was ever about. Where a defect can only be fixed
-- properly by a change too large to make on ship day, it is written up as a
-- known limitation instead of half-fixed.
--
-- 1. The widened generation cursor bills tenants who have MOVED OUT, bills
--    agreements terminated for cause, and double-bills a re-let unit.
-- 2. The ctid charge adoption can still abort the nightly job portfolio-wide,
--    and it silently re-prices and swallows one-off charge lines.
-- 3. The service-role exemption I claimed to close is still open — my guard
--    tests the one predicate that cannot tell the two cases apart.
-- 4. app.lease_renewal stays set for the rest of the transaction.
-- 5. anon holds EXECUTE on ten functions in production but not locally.
--
-- (An earlier draft of this header listed a sixth item — a far-future expected
-- payment date being deleted with only a NOTICE. That was fixed in
-- 20260808000600, which now records the previous values in
-- public.expected_date_horizon_cleared before clearing them, so there is no
-- work for this file to do and the numbering below runs 1-5. Left visible
-- rather than quietly renumbered, because a header that promises more than the
-- body delivers is exactly the kind of thing that gets read as a lost edit.)
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Only a renewal keeps billing after it ends. Nothing else does.
--
-- 20260808000600 widened the cursor to `l.status = 'active' or (l.status =
-- 'ended' and l.end_date >= v_this_month)` to close a real hole: renewing early
-- left the months between the renewal and the new term billed by nobody.
--
-- That predicate admits far more than a renewal. ANY agreement ended on or after
-- the 1st of the current month stays in it until the month is out. Reproduced:
--
--   * "Mark as ended" on the 10th — whose confirm dialog says in so many words
--     "No further rent will be raised against it" — then the nightly run on the
--     due day raises a full month's rent AND every recurring charge against a
--     tenant who has left.
--   * A unit re-let in the same month bills both tenancies:
--       New tenant  active            rent    60000.00
--       Old tenant  ended 2026-08-10  rent    50000.00
--       Old tenant  ended 2026-08-10  charge   3000.00
--       TOTAL BILLED ON ONE UNIT FOR AUGUST   113000.00
--   * An agreement terminated for cause is billed 45,000 for the month it was
--     terminated in.
--
-- It also contradicts ASSUMPTIONS 3.6, which states in writing that rent
-- generation is active-leases-only.
--
-- The distinguishing feature of the gap that needed closing is not that the
-- agreement ended. It is that it ended BECAUSE IT WAS RENEWED — renew_lease is
-- the only thing that sets renewal_status = 'renewed', and it is the only case
-- where the term deliberately outlives the status. Ending, terminating and
-- re-letting all leave renewal_status alone.
--
-- So the predicate names that directly. A tenant who moved out is billed
-- nothing; an agreement whose successor has not started yet is billed to the end
-- of its own term, which is what it is owed.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old text;
  v_new text;
  v_wide constant text :=
    E'    where l.status = \'active\'\n       or (l.status = \'ended\' and l.end_date >= v_this_month)';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_wide in v_old) = 0 then
    raise exception 'generate_rent_dues: the widened cursor was not found — refusing to guess';
  end if;

  v_new := replace(
    v_old, v_wide,
    E'    where l.status = \'active\'\n'
    || E'       or (l.status = \'ended\'\n'
    || E'           and l.renewal_status = \'renewed\'\n'
    || E'           and l.end_date >= v_this_month)'
  );
  execute v_new;
end
$gen$;

do $health$
declare
  v_old text;
  v_new text;
  v_wide constant text :=
    '(l.status = ''active'' or (l.status = ''ended'' and l.end_date >= v_month))';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position(v_wide in v_old) = 0 then
    raise exception 'rent_generation_health: the widened filter was not found';
  end if;

  -- The banner must agree with generation exactly, or it reports unbilled months
  -- that generation will never raise — which is the BUG-004 symptom from the
  -- first audit, arriving by yet another road.
  v_new := replace(
    v_old, v_wide,
    '(l.status = ''active'' or (l.status = ''ended'' and l.renewal_status = ''renewed'' and l.end_date >= v_month))'
  );
  execute v_new;
end
$health$;


-- -----------------------------------------------------------------------------
-- 2. The charge adoption is removed. All of it.
--
-- The premise it rested on was simply false. The comment I wrote said a charge
-- line with no rule behind it "can only be true of a line whose rule was
-- deleted". It is also true of every ONE-OFF charge: ASSUMPTIONS 3.15 and the
-- Add-a-charge form define a one-off as exactly that shape — kind='charge', a
-- free-text label, no lease_charge_id. The two are indistinguishable in the
-- schema, and adoption matched on label.
--
-- Two consequences, both reproduced through a real property_manager session:
--
--   * A one-off called "Maintenance" on a lease that also has a recurring
--     "Maintenance" rule gets adopted, which sets lease_charge_id on a row that
--     already has a sibling under that rule — violating rent_dues_charge_uk.
--     generate_rent_dues is one transaction, so the whole nightly pass rolls
--     back, for every property, every night:
--       NIGHTLY ABORTED: 23505 / duplicate key ... "rent_dues_charge_uk"
--       unrelated lease 2 rent rows after the run: 0
--     BUG-001 was therefore never fixed. It was moved.
--
--   * Where it does not abort, it destroys money. A ₹25,000 lift-repair recovery
--     entered as a one-off called "Maintenance" was adopted by the ₹2,000
--     recurring rule and re-priced:
--       before nightly: one-off amount = 25000.00
--       after  nightly: rows = 1, amount = 2000.00
--     ₹23,000 of billed debt erased with no audit entry, and the recurring
--     charge for that month never raised at all, because the function returned
--     true and skipped its INSERT. `limit 1` with no ORDER BY also made it
--     arbitrary which of two same-named lines was rewritten, and a catch-up
--     backfill applies this to every month it fills.
--
-- So the function goes back to exactly what it was before 20260808000500: insert,
-- and DO NOTHING if this rule already raised this month.
--
-- KNOWN LIMITATION, ACCEPTED FOR THIS RELEASE. Deleting a recurring rule and
-- re-adding it still leaves the month with two charge lines — the orphan from the
-- old rule and a fresh one from the new. That is the bug the last two migrations
-- were chasing. It is visible in the ledger, it does not stop the nightly job,
-- it does not erase anything, and nobody has to guess which line is which. Every
-- cure written for it so far has been worse: a portfolio-wide outage, a silent
-- re-pricing of paid months, and a ₹23,000 deletion.
--
-- Fixing it properly needs the schema to record WHY a line has no rule — an
-- origin column separating "raised by a rule that was later deleted" from
-- "entered by hand" — plus a backfill. That is a change to make deliberately,
-- with its own tests, not on the morning of a deploy. Written up in
-- ASSUMPTIONS 5.25.
-- -----------------------------------------------------------------------------
create or replace function public.raise_charge_for_month(p_charge_id uuid, p_period_start date)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c          public.lease_charges%rowtype;
  v_end      date := (date_trunc('month', p_period_start) + interval '1 month' - interval '1 day')::date;
  v_due_date date;
  v_due_day  int;
  v_days     int;
begin
  select lc.* into c from public.lease_charges lc where lc.id = p_charge_id;

  if not found or not c.active then
    return false;
  end if;

  if p_period_start < c.start_month
     or (c.end_month is not null and p_period_start > c.end_month) then
    return false;
  end if;

  select rd.due_date into v_due_date
  from public.rent_dues rd
  where rd.lease_id = c.lease_id
    and rd.period_start = p_period_start
    and rd.kind = 'rent';

  if v_due_date is null then
    -- The lease's due day. This read c.due_day until 20260808000600, and
    -- lease_charges has never had that column; it would have raised 42703 the
    -- first time a charge outlived its rent.
    select l.due_day into v_due_day from public.leases l where l.id = c.lease_id;
    v_due_day  := coalesce(v_due_day, 1);
    v_days     := extract(day from v_end)::int;
    v_due_date := (date_trunc('month', p_period_start)::date + (least(v_due_day, v_days) - 1));
  end if;

  insert into public.rent_dues
    (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
  values
    (c.lease_id, p_period_start, v_end, v_due_date, c.amount, 'charge', c.name, c.id)
  -- The WHERE restates the partial index's predicate; without it Postgres cannot
  -- infer it. DO NOTHING, so a month already raised keeps the amount it was
  -- raised with (ASSUMPTIONS 3.15) and a routine re-run changes nothing.
  on conflict (lease_id, period_start, lease_charge_id) where lease_charge_id is not null
    do nothing;

  return true;
end;
$$;


-- -----------------------------------------------------------------------------
-- 3. The service-role exemption, closed properly this time.
--
-- 20260808000600 replaced `if auth.uid() is null then return new` with
-- `if not public.request_is_end_user() then return new` and claimed that
-- distinguished a database job from the service-role key. It does not:
-- request_is_end_user() is defined as `role is not null and role <> 'service_role'`,
-- so it returns FALSE for service_role — and the guard waves it through exactly
-- as before. Reproduced: a lease re-pointed at a different unit AND a different
-- tenant, with forged lineage and renewal_status = 'renewed', all accepted.
--
-- I swapped one predicate for another without checking that the new one answers
-- the question I was asking. It answers a different one, and it answers it the
-- same way for both cases.
--
-- What actually separates them is whether there is a request role at all.
-- pg_cron, seed.sql and migrations run with no JWT and the role GUC at 'none', so
-- the resolved role is NULL. A service-role JWT resolves to 'service_role'. Only
-- the first is a database job.
-- -----------------------------------------------------------------------------
create or replace function public.request_role_name()
returns text
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(
           nullif(current_setting('request.jwt.claim.role', true), ''),
           nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
           nullif(current_setting('role', true), 'none')
         );
$$;

create or replace function public.enforce_lease_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app_role := public.current_app_role();
begin
  -- A genuine database job: no JWT and no assumed role. pg_cron, seed.sql and
  -- the migration runner all land here. A service-role JWT does NOT — it
  -- resolves to 'service_role' and falls through to the checks below, where
  -- current_app_role() is null and the final raise catches it.
  if public.request_role_name() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    return new;
  end if;

  if v_role = 'property_manager' then
    if tg_op = 'INSERT' then
      if new.renewed_from_lease_id is not null
         and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
      then
        raise exception
          'Renewal history cannot be set by hand. Use Renew on the agreement it follows'
          using errcode = '42501';
      end if;
      if new.renewal_status = 'renewed'::renewal_status
         and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
      then
        raise exception
          'Whether an agreement has been renewed is set by renewing it, not by hand'
          using errcode = '42501';
      end if;
      return new;
    end if;

    if new.id is distinct from old.id
       or new.created_at is distinct from old.created_at
    then
      raise exception 'A lease record cannot be re-identified'
        using errcode = '42501';
    end if;

    if new.unit_id is distinct from old.unit_id
       or new.tenant_id is distinct from old.tenant_id
    then
      raise exception
        'A lease cannot be moved to a different unit or tenant. End this lease and create a new one instead'
        using errcode = '42501';
    end if;

    if new.renewed_from_lease_id is distinct from old.renewed_from_lease_id then
      raise exception
        'Renewal history cannot be edited. Use Renew on the agreement it follows'
        using errcode = '42501';
    end if;

    if new.renewal_status = 'renewed'::renewal_status
       and old.renewal_status is distinct from 'renewed'::renewal_status
       and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
    then
      raise exception
        'Whether an agreement has been renewed is set by renewing it, not by hand'
        using errcode = '42501';
    end if;

    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;


-- -----------------------------------------------------------------------------
-- 4. renew_lease clears its own flag.
--
-- set_config(..., true) is transaction-LOCAL, not statement-local, and
-- renew_lease never cleared it. Reproduced: after the RPC returns, the flag is
-- still '1' and a later statement in the same transaction can set
-- renewal_status by hand.
--
-- Not reachable from the browser today — PostgREST runs one RPC per transaction
-- and a client cannot set app.* — but it is off the moment any server-side code
-- wraps renew_lease in a transaction with anything else, and a guard that
-- depends on nobody ever doing that is not a guard.
-- -----------------------------------------------------------------------------
do $renew3$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'renew_lease';

  if position('  return v_new_id;' in v_old) = 0 then
    raise exception 'renew_lease: return not found — refusing to leave the flag set';
  end if;

  v_new := replace(
    v_old,
    E'  return v_new_id;',
    E'  -- Down again before we hand control back: the flag exists for the two\n'
    || E'  -- writes above and nothing else in this transaction.\n'
    || E'  perform set_config(''app.lease_renewal'', '''', true);\n\n'
    || E'  return v_new_id;'
  );
  execute v_new;
end
$renew3$;


-- -----------------------------------------------------------------------------
-- 5. anon must not hold EXECUTE on anything in public.
--
-- 20260803000300 revokes the BUILT-IN default for PUBLIC, which is the right
-- thing and is where the repo believed this was handled. Supabase additionally
-- issues its own schema-scoped `alter default privileges in schema public grant
-- all on functions to anon, authenticated, service_role`, which is a separate ACL
-- entry that revoke never touches. The local shim does not create it, so
-- 02_rls_test's "anon cannot execute any function in public" passes locally and
-- fails on a real project — ten functions are anon-callable in production.
--
-- No data leaks today: anon has no table privileges, and the two helpers that
-- would matter return zero rows without a JWT. But the invariant the suite
-- asserts does not hold where it counts, and that is worth more than the ten
-- functions.
-- -----------------------------------------------------------------------------
do $anon$
declare
  r record;
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    raise notice 'no anon role (local shim) — nothing to revoke';
    return;
  end if;

  -- Both roles. The invariant 02_rls_test asserts is that a function created
  -- from now on is closed until somebody grants it explicitly, and Supabase's
  -- default ACL grants to anon AND authenticated. Revoking a DEFAULT does not
  -- touch privileges already granted, so every function that exists keeps
  -- working; only newly created ones start closed, which is the point.
  execute 'alter default privileges in schema public revoke execute on functions from anon';
  execute 'alter default privileges in schema public revoke execute on functions from authenticated';

  for r in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prokind = 'f'
       and has_function_privilege('anon', p.oid, 'EXECUTE')
  loop
    execute format('revoke all on function %s from anon', r.sig);
  end loop;
end
$anon$;
