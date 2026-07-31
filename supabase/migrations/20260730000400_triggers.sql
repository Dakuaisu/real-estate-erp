-- =============================================================================
-- 20260730000400_triggers.sql
--   * audit_log population via triggers (Section 7.8) — not application logging,
--     so it cannot be silently skipped
--   * column-level guard on lease updates, which RLS cannot express
--   * expected_payment_date resolution when a payment clears the balance
-- =============================================================================


-- -----------------------------------------------------------------------------
-- audit_write() — generic row auditor for leases / payments /
-- expected_payment_history (Section 7.8).
--
-- actor is auth.uid() when there is a session, and NULL for database-side
-- actions (pg_cron rent-due generation, nightly resolution job).
-- -----------------------------------------------------------------------------
create or replace function public.audit_write()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor     uuid := auth.uid();
  v_entity_id uuid;
  v_before    jsonb;
  v_after     jsonb;
begin
  if tg_op = 'INSERT' then
    v_after     := to_jsonb(new);
    v_entity_id := (v_after ->> 'id')::uuid;
  elsif tg_op = 'UPDATE' then
    v_before := to_jsonb(old);
    v_after  := to_jsonb(new);
    -- Skip no-op updates so the log stays readable.
    if v_before = v_after then
      return null;
    end if;
    v_entity_id := (v_after ->> 'id')::uuid;
  else
    v_before    := to_jsonb(old);
    v_entity_id := (v_before ->> 'id')::uuid;
  end if;

  -- audit_log.actor is FK to profiles; a session whose profile has been deleted
  -- (or a database-side action) is recorded as a NULL actor rather than failing
  -- the write.
  if v_actor is not null
     and not exists (select 1 from public.profiles p where p.id = v_actor) then
    v_actor := null;
  end if;

  insert into public.audit_log (actor, action, entity, entity_id, before, after)
  values (v_actor, lower(tg_op), tg_table_name, v_entity_id, v_before, v_after);

  return null;
end;
$$;

drop trigger if exists audit_leases on public.leases;
create trigger audit_leases
  after insert or update or delete on public.leases
  for each row execute function public.audit_write();

drop trigger if exists audit_payments on public.payments;
create trigger audit_payments
  after insert or update or delete on public.payments
  for each row execute function public.audit_write();

drop trigger if exists audit_expected_payment_history on public.expected_payment_history;
create trigger audit_expected_payment_history
  after insert or update or delete on public.expected_payment_history
  for each row execute function public.audit_write();


-- -----------------------------------------------------------------------------
-- enforce_lease_update_column_scope()
--
-- Section 4 says a property_manager may "set expected-payment dates" on their
-- assigned leases — and nothing else on the lease. RLS has no column
-- granularity, and Postgres column privileges are per database role (every app
-- user shares `authenticated`), so this restriction is enforced by a trigger.
-- It is still database-level enforcement, not an application permission check:
-- there is no code path from the app that can bypass it.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_lease_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app_role := public.current_app_role();
begin
  -- No JWT: pg_cron and SECURITY DEFINER database jobs are unrestricted.
  if auth.uid() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    return new;
  end if;

  if v_role = 'property_manager' then
    if new.id                 is distinct from old.id
       or new.unit_id          is distinct from old.unit_id
       or new.tenant_id        is distinct from old.tenant_id
       or new.rent_amount      is distinct from old.rent_amount
       or new.due_day          is distinct from old.due_day
       or new.escalation_terms is distinct from old.escalation_terms
       or new.deposit          is distinct from old.deposit
       or new.status           is distinct from old.status
       or new.created_at       is distinct from old.created_at
    then
      raise exception
        'A property manager may only change the expected payment date on a lease'
        using errcode = '42501';
    end if;
    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;

drop trigger if exists enforce_lease_update_scope on public.leases;
create trigger enforce_lease_update_scope
  before update on public.leases
  for each row execute function public.enforce_lease_update_column_scope();


-- -----------------------------------------------------------------------------
-- resolve_expected_date_on_payment()
--
-- Section 5 says an expected_payment_history row is written "when
-- leases.expected_payment_date resolves". The nightly job (Section 7.4) covers
-- dates that have already elapsed; this covers the other way a date resolves —
-- the tenant actually pays, on or before the date. Without it, a tenant who pays
-- early would keep a stale expected date on file and never get a 'kept' row.
--
-- SECURITY DEFINER because expected_payment_history has no client-facing insert
-- policy by design.
-- -----------------------------------------------------------------------------
create or replace function public.resolve_expected_date_on_payment()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_lease       record;
  v_balance     jsonb;
  v_outstanding numeric(14, 2);
begin
  select l.id, l.tenant_id, l.expected_payment_date
    into v_lease
  from public.leases l
  where l.id = new.lease_id;

  if not found or v_lease.expected_payment_date is null then
    return null;
  end if;

  v_balance     := public.get_lease_balance(v_lease.id);
  v_outstanding := coalesce((v_balance ->> 'total_outstanding')::numeric, 0);

  -- Still money owed: the expected date stands, nothing to resolve yet.
  if v_outstanding > 0 then
    return null;
  end if;

  insert into public.expected_payment_history
    (lease_id, tenant_id, expected_date, balance_at_time, outcome, resolved_at)
  values
    (v_lease.id, v_lease.tenant_id, v_lease.expected_payment_date, 0, 'kept', now());

  update public.leases
     set expected_payment_date = null
   where id = v_lease.id;

  return null;
end;
$$;

drop trigger if exists resolve_expected_date_after_payment on public.payments;
create trigger resolve_expected_date_after_payment
  after insert on public.payments
  for each row execute function public.resolve_expected_date_on_payment();
