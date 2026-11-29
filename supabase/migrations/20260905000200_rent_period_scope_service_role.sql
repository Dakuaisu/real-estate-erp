-- =============================================================================
-- 20260905000200_rent_period_scope_service_role.sql
--
-- "Raise it now" could never have worked — again, for the second time, by the
-- same mistake in a newer file.
--
-- 20260805000200 fixed exactly this for generate_rent_dues's own guard, and
-- wrote down why: the Server Action checks the caller is the owner through the
-- CALLER's session, then calls generation with the SERVICE KEY, because
-- generation writes across the whole portfolio. Supabase presents that key to
-- Postgres as a JWT carrying `role: service_role` and NO subject — so inside
-- the call auth.uid() is null and is_owner_admin() is false. Asking "does this
-- call carry claims" is true of the service key as well as of a person, and the
-- two want opposite answers. `request_is_end_user()` exists to ask the right
-- question instead.
--
-- enforce_rent_period_scope() was written for rent_periods in 20260822000100,
-- three weeks after that fix, and did not carry it. Generation now writes
-- reminders rather than rent dues, so the button reaches this trigger instead —
-- and it refuses, with a message written for a completely different caller:
--
--     select public.generate_rent_dues(...)   -- as service_role
--     ERROR: Rent reminders are raised by the system, not by hand.
--            Ask the owner to add an earlier month
--     CONTEXT: enforce_rent_period_scope() line 31
--              insert into public.rent_periods ...
--              generate_rent_dues(date,integer,date) line 127
--
-- The nightly pg_cron job is unaffected, because it carries no JWT at all and
-- takes the `request_role_name() is null` short-circuit above. That is exactly
-- why this stayed invisible — as it did the first time.
--
-- TWO CHANGES, and the second is the one that would have caught the first.
--
-- 1. The service key is let through, on the same reasoning and with the same
--    predicate 20260805000200 introduced. This does not widen who may run
--    generation: EXECUTE on generate_rent_dues is granted to service_role alone
--    and revoked from public, anon and authenticated. The grant is the control,
--    as it always was.
--
-- 2. THE UNKNOWN-ROLE BRANCH IS MADE TO FAIL CLOSED, which it was not:
--
--        if v_role <> 'property_manager' then raise ... end if;
--
--    v_role is current_app_role(), which is NULL for any caller with no profile
--    row — the service key included. `NULL <> 'property_manager'` is NULL, not
--    TRUE, so the `if` never fired and an unrecognised caller fell PAST its own
--    rejection into the property_manager rules below it. That is why a
--    service-key insert was answered with advice about asking the owner: it was
--    being judged as a manager. `is distinct from` is NULL-safe and rejects.
--
--    Written the other way round this file would not have been needed twice —
--    the service key would have been refused loudly by the branch meant to
--    refuse unknown callers, instead of quietly inheriting a manager's rules.
--
-- Nothing about what a MANAGER or an OWNER may do changes. The manager still
-- cannot insert a reminder, cannot move one, and cannot un-tick one; the owner
-- still may, and is still stamped as the author of a tick.
--
-- COVERAGE. 05_lifecycle_test's "the service key can run generation by hand"
-- exercises the door this file opens. Nothing covered the doors it must leave
-- shut — this trigger had no assertions anywhere — so 05_lifecycle_test's
-- "who may do what" section gains four, in the same commit: a manager may tick
-- and is stamped as the ticker, and may not insert, un-tick, or move a
-- reminder. The $verify$ block below carries the service-key equivalents,
-- because a widening of this escape hatch passed all 754 assertions before
-- those existed.
-- =============================================================================

create or replace function public.enforce_rent_period_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role  app_role := public.current_app_role();
  v_actor uuid      := auth.uid();
  v_newly_settled boolean := new.settled_at is not null
                             and (tg_op = 'INSERT' or old.settled_at is null);
begin
  -- Clearing the tick clears its author, whatever the caller sent. Keeps
  -- rent_periods_settled_chk satisfiable from any client.
  if new.settled_at is null then
    new.settled_by := null;
  end if;

  -- pg_cron, the migration runner, generation. No request role, no JWT.
  if public.request_role_name() is null then
    return new;
  end if;

  -- CHANGED (1 of 2). The service key, for the ONE operation generation needs.
  --
  -- It carries claims, so it is not caught above, but it is not a person either
  -- — it is the server acting for an owner the Server Action has already
  -- checked. Same predicate and reasoning as 20260805000200.
  --
  -- NARROW ON PURPOSE. `return new` here without the inner test would wave the
  -- service key past the WHOLE of this trigger, including the column-scope and
  -- un-tick rules below — and 20260808000700 §3 (BUG-030) rejected exactly that
  -- predicate in exactly this position in enforce_lease_update_column_scope.
  -- 20260805000200's precedent covers an INSERT made BY generation; it says
  -- nothing about a direct UPDATE on a table service_role holds grants on and
  -- bypasses RLS on. An UPDATE therefore falls through to the unknown-role
  -- branch below, where v_role is null and the NULL-safe test refuses it.
  --
  -- `new.settled_at is null` costs nothing and states the shape: generation
  -- raises months, it never raises one already ticked.
  if not public.request_is_end_user() then
    if tg_op = 'INSERT' and new.settled_at is null then
      return new;
    end if;
  end if;

  if v_role = 'owner_admin' then
    if v_newly_settled and new.settled_by is null then
      new.settled_by := v_actor;
    end if;
    return new;
  end if;

  -- CHANGED (2 of 2). `is distinct from`, not `<>`. v_role is NULL for any
  -- caller with no profile row, and `NULL <> 'property_manager'` is NULL rather
  -- than TRUE — so this branch never fired for them and they fell through into
  -- the manager rules below instead of being refused here.
  if v_role is distinct from 'property_manager' then
    raise exception 'Not authorized to change a rent reminder' using errcode = '42501';
  end if;

  if tg_op = 'INSERT' then
    raise exception
      'Rent reminders are raised by the system, not by hand. Ask the owner to add an earlier month'
      using errcode = '42501';
  end if;

  if new.id           is distinct from old.id
     or new.lease_id     is distinct from old.lease_id
     or new.period_start is distinct from old.period_start
     or new.period_end   is distinct from old.period_end
     or new.due_date     is distinct from old.due_date
     or new.created_at   is distinct from old.created_at
  then
    raise exception
      'A rent reminder belongs to one agreement and one month, and neither can be edited'
      using errcode = '42501';
  end if;

  -- Un-ticking is the owner's call: it removes a record of somebody having said
  -- the money arrived.
  if old.settled_at is not null and new.settled_at is null then
    raise exception 'Only the owner can undo a rent tick' using errcode = '42501';
  end if;

  -- Only the act of ticking files it under you. Editing the note does not.
  if v_newly_settled then
    new.settled_by := v_actor;
  end if;

  return new;
end;
$$;


-- -----------------------------------------------------------------------------
-- Prove it here, so applying this file is itself the reproduction — and prove
-- the NARROWNESS, not just the fix. The wide version of this change (a bare
-- `return new`) passed all 754 assertions, because nothing anywhere asserted
-- what the service key must still be refused. These four do.
--
-- The fixture is unwound by a subtransaction rather than by DELETEs, so the
-- audit rows its triggers write go with it and this file leaves a real database
-- exactly as it found it.
-- -----------------------------------------------------------------------------
do $verify$
declare
  v_month     date := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  v_raised    boolean := false;   -- door that must be OPEN
  v_untick    boolean := false;   -- doors that must stay SHUT
  v_repoint   boolean := false;
  v_unknown   boolean := false;
begin
  begin
    declare
      v_prop uuid; v_unit uuid; v_ten uuid; v_lease uuid; v_other uuid; v_rp uuid;
      v_svc constant text := '{"iss":"supabase","role":"service_role"}';
    begin
      insert into public.properties (name, type, address)
      values ('_svc_check', 'residential', '1 Verify Road') returning id into v_prop;
      insert into public.units (property_id, label) values (v_prop, 'S1') returning id into v_unit;
      insert into public.units (property_id, label) values (v_prop, 'S2') returning id into v_other;
      insert into public.tenants (name, phone)
      values ('_svc_check', '+919990099998') returning id into v_ten;
      insert into public.leases (unit_id, tenant_id, due_day, start_date, status)
      values (v_unit, v_ten, 5, v_month, 'active') returning id into v_lease;

      -- 1. OPEN: the service key may raise a reminder. This is what the file is for.
      perform set_config('request.jwt.claims', v_svc, true);
      begin
        insert into public.rent_periods (lease_id, period_start, period_end, due_date)
        values (v_lease, v_month,
                (v_month + interval '1 month' - interval '1 day')::date, (v_month + 4))
        returning id into v_rp;
        v_raised := true;
      exception when others then
        v_raised := false;
      end;
      perform set_config('request.jwt.claims', '', true);

      if v_raised then
        -- Tick it as the system, so there is something to try to un-tick.
        update public.rent_periods set settled_at = now() where id = v_rp;

        -- 2. SHUT: the service key may not un-tick a settled month.
        perform set_config('request.jwt.claims', v_svc, true);
        begin
          update public.rent_periods set settled_at = null where id = v_rp;
          v_untick := false;
        exception when sqlstate '42501' then
          v_untick := true;
        end;

        -- 3. SHUT: nor move a reminder to another month.
        begin
          update public.rent_periods
             set period_start = (v_month + interval '1 month')::date
           where id = v_rp;
          v_repoint := false;
        exception when sqlstate '42501' then
          v_repoint := true;
        end;
        perform set_config('request.jwt.claims', '', true);
      end if;

      -- 4. SHUT: a caller carrying claims but holding no profile is refused by
      --    the unknown-role branch, not by the manager one it used to fall into.
      perform set_config('request.jwt.claims',
                         '{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000ff"}', true);
      perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000ff', true);
      begin
        insert into public.rent_periods (lease_id, period_start, period_end, due_date)
        values (v_lease, (v_month + interval '1 month')::date,
                (v_month + interval '2 months' - interval '1 day')::date,
                ((v_month + interval '1 month')::date + 4));
        v_unknown := false;
      exception when sqlstate '42501' then
        v_unknown := sqlerrm like '%Not authorized to change a rent reminder%';
      end;
      perform set_config('request.jwt.claims', '', true);
      perform set_config('request.jwt.claim.sub', '', true);
    end;

    raise exception using errcode = 'ZZ000', message = '__fixture_rollback__';
  exception when sqlstate 'ZZ000' then
    if sqlerrm <> '__fixture_rollback__' then raise; end if;
  end;

  if not v_raised then
    raise exception 'the service key still cannot raise a rent reminder';
  end if;
  if not v_untick then
    raise exception 'the service key can un-tick a settled reminder: the escape hatch is too wide';
  end if;
  if not v_repoint then
    raise exception 'the service key can move a reminder to another month: the escape hatch is too wide';
  end if;
  if not v_unknown then
    raise exception 'an unknown role is not being refused by its own branch';
  end if;

  raise notice 'rent reminder scope: service key may raise, may not un-tick or move; unknown role refused';
end
$verify$;
