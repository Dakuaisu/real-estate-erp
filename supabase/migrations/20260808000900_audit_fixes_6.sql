-- =============================================================================
-- 20260808000900_audit_fixes_6.sql
--
-- The two database edge cases from the 9 August audit that were deferred, now
-- that the reason for deferring one of them has been checked rather than
-- assumed.
--
-- 1. A7  Five attribution triggers still exempt the service-role key.
-- 2. A9  Electricity and charge due dates are not clamped to the tenancy, so a
--        line recorded before the month's rent row settles ahead of the rent.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The attribution guard stops trusting a caller with no auth.uid().
--
-- I deferred this on the grounds that it looked like a one-line predicate swap
-- and was not, and that making it bite might put the document upload route
-- behind an untraced guard. Half of that was right and half was laziness, so:
--
--   * It IS more than a predicate swap. request_role_name() being non-null does
--     not by itself refuse service_role, because the very next line waves
--     through anyone whose auth.uid() is null — which service_role always is.
--     Both had to move.
--   * The upload route was never at risk. It writes `documents`, which is
--     guarded by enforce_document_update_column_scope, not by this. Checked
--     rather than assumed this time: the five tables carrying
--     enforce_actor_column are tenants, lease_charges, lease_parties,
--     electricity_readings and deposit_entries, and no code path in the
--     application writes any of them with the admin client. The three admin-client
--     call sites touch documents, profiles and generate_rent_dues, and
--     generation writes only rent_dues.
--
-- So the shape is now the same as the lease guard's: a genuine database job —
-- pg_cron, seed.sql, the migration runner, all of which have no request role at
-- all — is exempt, and a service-role JWT is not. It falls through to the rules
-- below, where current_app_role() is null and the raise catches it.
--
-- Not reachable from a browser today either way. What it buys is that the guard
-- means what its comment says, and that the first route handler to write one of
-- these tables with the service key does not silently forge attribution on a
-- column that, for tenants, is an access grant.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_actor_column()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_col   text := tg_argv[0];
  v_actor uuid := auth.uid();
  v_old   uuid;
  v_new   uuid;
begin
  -- No request role at all: pg_cron, seed.sql, the migration runner. A
  -- service-role JWT resolves to 'service_role' and does NOT land here.
  if public.request_role_name() is null then
    return new;
  end if;

  if public.is_owner_admin() then
    return new;
  end if;

  -- An end user always has a sub. Anything else that gets this far — the
  -- service key, a token without one — has no identity to file a record under,
  -- and filing it under nobody is what this trigger exists to prevent.
  if v_actor is null then
    raise exception 'A record can only be filed under the person entering it'
      using errcode = '42501';
  end if;

  execute format('select ($1).%I', v_col) into v_new using new;

  if tg_op = 'INSERT' then
    if v_new is null then
      new := json_populate_record(new, json_build_object(v_col, v_actor));
      return new;
    end if;
    if v_new <> v_actor then
      raise exception 'A record can only be filed under the person entering it'
        using errcode = '42501';
    end if;
    return new;
  end if;

  execute format('select ($1).%I', v_col) into v_old using old;
  if v_new is distinct from v_old then
    raise exception 'Who recorded a change cannot be edited'
      using errcode = '42501';
  end if;
  return new;
end;
$$;


-- -----------------------------------------------------------------------------
-- 2. A due date cannot fall before the tenancy, whatever kind of line it is.
--
-- 20260808000400 fixed this for rent: a lease starting on the 20th with a due
-- day of the 1st was billed a full month due nineteen days before it began, so
-- the tenant was in arrears on the day the agreement was created. The clamp was
-- applied to rent and nowhere else.
--
-- Electricity and charges compute the same fallback due date — the lease's due
-- day within the period — whenever the month has no rent row yet to copy one
-- from. Record a meter reading or add a charge in that window on a mid-month
-- tenancy and the line lands before the start date, exactly as rent used to.
--
-- The consequence is not only a wrong date. FIFO allocates by due_date, so that
-- line sorts AHEAD of the rent for the same month: the tenant's first payment
-- settles their electricity before their rent, the rent stays outstanding, and
-- the follow-up list chases the wrong figure. Reproduced in the audit as a
-- first-partial-month inversion.
--
-- Clamped, not skipped, for the same reason rent is: skipping gives away days
-- the tenant did occupy. This is not proration and does not open that question —
-- it only stops a date being earlier than the tenancy it belongs to.
-- -----------------------------------------------------------------------------
do $charge$
declare
  v_old text;
  v_new text;
  v_line constant text :=
    E'    v_due_date := (date_trunc(\'month\', p_period_start)::date + (least(v_due_day, v_days) - 1));';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'raise_charge_for_month';

  if position(v_line in v_old) = 0 then
    raise exception 'raise_charge_for_month: the fallback due date was not found';
  end if;

  v_new := replace(
    v_old, v_line,
    v_line
    || E'\n\n'
    || E'    -- Never before the tenancy. FIFO orders by due_date, so a charge\n'
    || E'    -- dated before the lease began settles ahead of the rent for the\n'
    || E'    -- same month.\n'
    || E'    --\n'
    || E'    -- Wrapped in coalesce, and the subquery is not filtered on\n'
    || E'    -- start_date. A plpgsql SELECT INTO that matches no row assigns\n'
    || E'    -- NULL rather than leaving the variable alone, so filtering out a\n'
    || E'    -- null start_date nulled the due date instead of skipping the\n'
    || E'    -- clamp — a not-null violation on every lease with no start date.\n'
    || E'    -- greatest() already ignores a null second argument, so no filter\n'
    || E'    -- is needed at all.\n'
    || E'    v_due_date := coalesce(\n'
    || E'      (select greatest(v_due_date, l.start_date)\n'
    || E'         from public.leases l where l.id = c.lease_id),\n'
    || E'      v_due_date\n'
    || E'    );'
  );
  execute v_new;
end
$charge$;

do $elec$
declare
  v_old text;
  v_new text;
  v_line text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'sync_electricity_due';

  -- The same fallback, written slightly differently in this function. Matched on
  -- its own text rather than assumed identical to the charge one, because a
  -- replace that silently matches nothing is the failure mode this whole file
  -- exists to stop repeating.
  v_line := (regexp_match(v_old, '(\s*v_due_date := \(date_trunc\(''month''[^;]*;)'))[1];

  if v_line is null then
    raise exception 'sync_electricity_due: the fallback due date was not found';
  end if;

  v_new := replace(
    v_old, v_line,
    v_line
    || E'\n\n'
    || E'    -- Never before the tenancy — see raise_charge_for_month, including\n'
    || E'    -- why this is a coalesce and not a SELECT INTO.\n'
    || E'    v_due_date := coalesce(\n'
    || E'      (select greatest(v_due_date, l.start_date)\n'
    || E'         from public.leases l where l.id = new.lease_id),\n'
    || E'      v_due_date\n'
    || E'    );'
  );
  execute v_new;
end
$elec$;
