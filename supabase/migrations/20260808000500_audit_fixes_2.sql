-- =============================================================================
-- 20260808000500_audit_fixes_2.sql
--
-- A second pass over the whole codebase before the first production deploy.
-- Six defects, every one reproduced against this schema before it was touched
-- and re-run against the fix afterwards. Three of them are mine, introduced by
-- 20260808000400 four hours earlier or left behind by it.
--
-- The through-line: 20260808000400 fixed the UPDATE path of a guard and left
-- the INSERT path open, fixed the nightly generation path and left the manual
-- catch-up path open, and pinned one attribution column while four others of
-- exactly the same kind stayed unpinned. A guard that covers one of two doors
-- reads, from the outside, exactly like a guard that covers both.
--
-- 1. leases_insert never constrained tenant_id — a manager could attach ANY
--    tenant in the portfolio to a unit of their own and read that tenant's
--    documents. Cross-property breach of exactly the boundary 20260803000500
--    says it is preserving.
-- 2. The renewal-lineage guard fires BEFORE UPDATE only, so the column it
--    protects is freely forgeable on INSERT.
-- 3. Four attribution columns can be set to another user's id.
-- 4. tenants.created_by is an access grant, not a label, and nothing pinned it.
-- 5. generate_rent_dues(p_from => …) discards the billing anchor, so a catch-up
--    backfill re-creates the double-billing 20260808000400 exists to prevent.
-- 6. Removing and re-adding a charge bills the month twice, because ON DELETE
--    SET NULL moves the already-raised row outside its partial unique index.
-- 7. Every read path takes "today" from current_date, which is UTC on Supabase,
--    while every write path takes it from the Indian calendar. Between midnight
--    and 05:30 IST the two disagree and the app is a day behind.
-- 8. The nightly resolve pass clears an expected payment date it did not read,
--    discarding a follow-up date a manager agreed seconds earlier.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. leases_insert must constrain the tenant, not just the unit.
--
-- Reproduced as an ordinary property_manager over PostgREST: create an empty
-- unit on a property you are assigned to (units_insert allows it), then insert a
-- lease naming that unit and a tenant who leases somewhere else entirely. The
-- WITH CHECK only ever asked can_access_unit(unit_id), so it passed. The moment
-- the row lands, can_access_tenant() is true for the victim and the manager has
--
--   VICTIM Tenant / +919990000002 / victim@test
--   VICTIM-PAN-card.pdf
--
-- plus UPDATE on the tenant row — their phone number was overwritten in the
-- reproduction. It is permanent: leases_delete is owner_admin only, and
-- my_leased_tenant_ids() deliberately includes ended leases, so ending the sham
-- agreement does not take the access away.
--
-- The predicate is my_tenant_ids(), not can_access_tenant(). That distinction is
-- the whole fix. can_access_tenant() answers "does this tenant already lease
-- somewhere I can reach", which is FALSE for a brand-new tenant — and the
-- documented workflow is that the office enters a tenant and a manager then
-- starts their first agreement. Using it here would have blocked the ordinary
-- case and looked like a fix. my_tenant_ids() is the same predicate
-- tenants_select uses, and it carries the "nobody's tenant yet" branch that
-- makes that workflow legal, while still excluding a tenant whose only lease is
-- on somebody else's property.
-- -----------------------------------------------------------------------------
drop policy if exists leases_insert on public.leases;
create policy leases_insert on public.leases
  for insert to authenticated
  with check (
    public.is_owner_admin()
    or (
      public.current_app_role() = 'property_manager'
      and public.can_access_unit(unit_id)
      and tenant_id in (select public.my_tenant_ids())
    )
  );


-- -----------------------------------------------------------------------------
-- 2 + 3 + 4. Attribution and lineage columns, pinned on both INSERT and UPDATE.
--
-- enforce_lease_update_column_scope() has always been attached BEFORE UPDATE,
-- which was right when every column it guarded (id, created_at, unit_id,
-- tenant_id) was one that only exists after the row does. 20260808000400 added
-- renewed_from_lease_id to it, and that one IS set at INSERT — by renew_lease,
-- legitimately. So the guard went on protecting the door nobody was using.
--
-- Reproduced: the UPDATE is refused with the intended message, and the identical
-- forgery succeeds on INSERT. A forged lineage is worse than the deposit
-- misreport the original note describes, because lease_billing_anchor() reads
-- the same column: point a new agreement at an older one and generation skips it
-- for as many months as the predecessor was billed, while rent_generation_health
-- — which uses the same anchor — reports nothing wrong.
--
-- renew_lease is the one legitimate writer, so it announces itself with a
-- transaction-local setting rather than the trigger trying to infer intent from
-- the shape of the row. Inference was the alternative and it is not sound: every
-- structural property of a genuine renewal is reachable by a manager who is
-- willing to end an agreement first.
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
    if tg_op = 'INSERT' then
      -- The only column of this kind that can be set as the row is created.
      -- renew_lease sets app.lease_renewal for the duration of its transaction;
      -- nothing else may write the column at all.
      if new.renewed_from_lease_id is not null
         and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
      then
        raise exception
          'Renewal history cannot be set by hand. Use Renew on the agreement it follows'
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

    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;

drop trigger if exists enforce_lease_update_scope on public.leases;
create trigger enforce_lease_update_scope
  before insert or update on public.leases
  for each row execute function public.enforce_lease_update_column_scope();


-- -----------------------------------------------------------------------------
-- The four attribution columns, and the one that is not merely an attribution.
--
-- tenants.created_by is read by tenants_select and by my_tenant_ids(), so it is
-- an access grant wearing a label's clothing. Reproduced: a manager who can
-- currently reach a tenant PATCHes created_by to their own id; the owner then
-- removes every one of their property assignments; properties, units, leases and
-- payments all correctly go to zero, and the tenant row, that tenant's
-- documents, and write access to both survive. Revoking a manager's scope did
-- not revoke it.
--
-- lease_charges.created_by, lease_parties.created_by,
-- electricity_readings.recorded_by and deposit_entries.recorded_by are ordinary
-- attribution, and 20260804000600 argues the audit log is the only thing that
-- can attribute a change under a shared login. That argument only holds if the
-- attribution is true. documents.uploaded_by and payments.logged_by are already
-- guarded against exactly this, which is what makes these four an oversight
-- rather than a decision.
--
-- Null is filled in rather than refused: the panels do not send these columns
-- today, so refusing would break them, and a null author is no more useful than
-- a forged one.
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
  -- request_is_end_user(), not `auth.uid() is null`. The two are not the same
  -- and the difference is not academic: seed.sql and the SQL suite both write as
  -- the table owner while a JWT sub from an earlier statement is still set on
  -- the session, so auth.uid() is non-null for a caller that is plainly not an
  -- end user. My first version used auth.uid() and broke a passing test —
  -- "a prospective tenant is offered to the manager placing them" — which is how
  -- I found it. 20260805000200 introduced this helper for exactly this shape of
  -- mistake.
  if not public.request_is_end_user() then
    return new;
  end if;
  if v_actor is null then
    return new;
  end if;
  if public.is_owner_admin() then
    return new;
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

drop trigger if exists pin_tenants_created_by on public.tenants;
create trigger pin_tenants_created_by
  before insert or update on public.tenants
  for each row execute function public.enforce_actor_column('created_by');

drop trigger if exists pin_lease_charges_created_by on public.lease_charges;
create trigger pin_lease_charges_created_by
  before insert or update on public.lease_charges
  for each row execute function public.enforce_actor_column('created_by');

drop trigger if exists pin_lease_parties_created_by on public.lease_parties;
create trigger pin_lease_parties_created_by
  before insert or update on public.lease_parties
  for each row execute function public.enforce_actor_column('created_by');

drop trigger if exists pin_electricity_recorded_by on public.electricity_readings;
create trigger pin_electricity_recorded_by
  before insert or update on public.electricity_readings
  for each row execute function public.enforce_actor_column('recorded_by');

drop trigger if exists pin_deposit_recorded_by on public.deposit_entries;
create trigger pin_deposit_recorded_by
  before insert or update on public.deposit_entries
  for each row execute function public.enforce_actor_column('recorded_by');


-- -----------------------------------------------------------------------------
-- 5. The predecessor floor, which an explicit p_from must not cross.
--
-- lease_billing_anchor() carries two rules at once: never before this
-- agreement's own first billed month, and never before the month AFTER the
-- predecessor's last billed month. The first is a convenience and its bypass is
-- caught by rent_dues_rent_uk. The second is the fix for the audit's only S1 and
-- there is no index behind it — the two rows sit on two different leases, so the
-- database cannot catch it.
--
-- generate_rent_dues discards BOTH when p_from is given. Reproduced: renew
-- mid-August, let the nightly run do the right thing, then run the catch-up
-- backfill an owner runs after an outage, and August comes out as
--
--   55000.00 on NEW lease  +  50000.00 on OLD lease
--
-- for one continuous tenancy. Splitting the floor out lets p_from keep
-- overriding the rule it is meant to override and stop crossing the one it is
-- not. greatest() ignores nulls, so a lease that is not a renewal is unaffected.
-- -----------------------------------------------------------------------------
create or replace function public.lease_predecessor_floor(p_lease_id uuid)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  select (max(rd.period_start) + interval '1 month')::date
    from public.rent_dues rd
   where rd.lease_id = (
           select l.renewed_from_lease_id from public.leases l where l.id = p_lease_id
         )
     and rd.kind = 'rent';
$$;

do $fix$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  -- One line, replaced in the deployed definition rather than transcribed. A
  -- 157-line money function retyped by hand is a worse risk than this is.
  v_new := replace(
    v_old,
    'v_earliest := v_from_month;',
    'v_earliest := greatest(v_from_month, public.lease_predecessor_floor(r.id));'
  );

  if v_new = v_old then
    raise exception
      'generate_rent_dues: the p_from branch was not found — refusing to leave it unfixed';
  end if;
  if (length(v_old) - length(replace(v_old, 'v_earliest := v_from_month;', ''))) <> 27 then
    raise exception 'generate_rent_dues: expected exactly one p_from assignment';
  end if;

  execute v_new;
end
$fix$;


-- -----------------------------------------------------------------------------
-- 6. A charge line removed and re-added must not bill the month twice.
--
-- rent_dues_charge_uk is partial on `lease_charge_id is not null`, and
-- lease_charges' foreign key is ON DELETE SET NULL. Deleting a charge therefore
-- moves every month it had already raised OUT of the index that is supposed to
-- keep it unique. The panel offers no way to edit an amount, so correcting a
-- wrong figure MUST be remove-and-re-add — the one workflow the schema cannot
-- survive. Reproduced:
--
--   after add      : Maintenance 2000.00 orphan=false
--   after remove   : Maintenance 2000.00 orphan=true
--   after re-add   : Maintenance 3000.00 orphan=false | Maintenance 2000.00 orphan=true
--   August billed  : 25000.00, where 23000.00 is owed
--
-- The index moves to (lease_id, period_start, label) for charge rows, which is
-- the thing that actually has to be unique — a month cannot carry two lines with
-- the same name whether or not either still points at a live rule.
--
-- Existing orphans are deliberately LEFT WHERE THEY ARE. My first attempt
-- deleted them, on the reasoning that a line whose rule is gone cannot be
-- explained on a bill. That was wrong and would have destroyed money: an
-- orphaned line is still billed, a tenant may already have paid against it, and
-- FIFO allocation would silently re-point that payment at a different period.
-- Nothing about a deleted RULE makes the CHARGE it already raised untrue.
--
-- Instead the re-add adopts the orphan (see raise_charge_for_month below), which
-- is both safe and what the person is actually trying to do: they removed the
-- rule because they typed the wrong amount, and re-adding it corrects the month
-- in place rather than billing it twice or refusing outright.
-- -----------------------------------------------------------------------------
-- NOTE (added before first deploy): this section originally installed
-- rent_dues_charge_label_uk, guarded by a DO block that ABORTED the migration if
-- any two charge lines in one month already shared a label. Both are gone.
--
-- The index was wrong — two one-off charges with the same name in one month is
-- something the Add-a-charge form allows on purpose — and 20260808000600 drops
-- it. The guard was worse: it would have stopped `supabase db push` dead,
-- halfway through, on a database imported from spreadsheets, leaving migrations
-- 500 and 600 unapplied while the ledger looked fine. A pre-deploy check must
-- not refuse to deploy over a state the application permits.
--
-- The orphan problem this was reaching for is handled in 20260808000600, and
-- its remaining limitation is written up there.

-- And the writer has to know about it. Left alone, raise_charge_for_month still
-- infers the OLD partial index, which the orphan is no longer in, so re-adding a
-- charge turned the silent double-bill into a hard duplicate-key error — a
-- straight swap of one broken workflow for another. Caught by running the
-- reproduction again rather than by reading the diff.
--
-- `do update` rather than `do nothing`: the row that conflicts is the line the
-- old rule raised, and the person re-adding the charge is correcting it. Adopt
-- it — take the new amount and re-link it to the live rule — so the month ends
-- up with exactly one line, at the figure they just typed, owned by a rule that
-- still exists. `do nothing` would have left the wrong amount standing and
-- looked, from the panel, like the correction had been ignored.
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
    v_due_day  := coalesce(c.due_day, 1);
    v_days     := extract(day from v_end)::int;
    v_due_date := (date_trunc('month', p_period_start)::date + (least(v_due_day, v_days) - 1));
  end if;

  insert into public.rent_dues
    (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
  values
    (c.lease_id, p_period_start, v_end, v_due_date, c.amount, 'charge', c.name, c.id)
  -- The WHERE restates the partial index's predicate; without it Postgres
  -- reports "no unique or exclusion constraint matching the ON CONFLICT
  -- specification".
  on conflict (lease_id, period_start, label) where kind = 'charge'
    do update set amount          = excluded.amount,
                  due_date        = excluded.due_date,
                  lease_charge_id = excluded.lease_charge_id;

  return true;
end;
$$;


-- -----------------------------------------------------------------------------
-- 8. The nightly resolve pass must clear only the date it actually read.
--
-- The loop reads a lease's expected_payment_date from a cursor snapshot, writes
-- the history row, and then clears the column with `where id = r.id` and no
-- value test. Under READ COMMITTED that UPDATE re-reads the current row version,
-- so a date a manager agreed with a tenant seconds earlier — while the job was
-- running — is discarded. The tenant never comes back onto the follow-up list.
--
-- Its sibling resolve_expected_date_on_payment() takes FOR UPDATE and re-reads
-- for exactly this reason (20260808000100); this one takes nothing.
-- -----------------------------------------------------------------------------
do $fix$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'resolve_expected_payment_dates';

  v_new := replace(
    v_old,
    E'    update public.leases\n       set expected_payment_date = null\n     where id = r.id;',
    E'    update public.leases\n       set expected_payment_date = null\n     where id = r.id\n'
    || E'       and expected_payment_date = r.expected_payment_date;'
  );

  if v_new = v_old then
    raise exception
      'resolve_expected_payment_dates: the clearing update was not found — refusing to leave it unfixed';
  end if;

  execute v_new;
end
$fix$;


-- -----------------------------------------------------------------------------
-- 7. "Today" means the Indian calendar day, everywhere.
--
-- Seven functions declare `p_as_of date default current_date`. current_date is
-- the session's calendar date, which on Supabase is UTC — and India is UTC+5:30,
-- so between midnight and 05:30 IST the database is still on yesterday. Every
-- client call site passes no argument at all, so every one of them takes the
-- default. Reproduced at 02:00 IST with rent that fell due on the 8th and a
-- tenant who promised the 9th:
--
--   follow-up rows with the UTC date (2026-08-08): 0
--   follow-up rows with the IST date (2026-08-09): 2
--
-- The owner opens the app and reads "All clear" while two tenants owe money.
-- The same shift dates the statement's "As at" line to yesterday on a document
-- handed to a tenant, and can leave the rent-not-raised banner reporting a month
-- that "Raise it now" then refuses to raise — which is the BUG-004 symptom
-- 20260808000400 was written to remove, arriving by a different road.
--
-- 20260730000050 sets the database timezone and is the intended mitigation, but
-- it swallows insufficient_privilege and only reaches new connections;
-- 20260804000500 already said so in writing and moved two CHECK constraints onto
-- an explicit expression for that reason. This finishes that job. An explicit
-- expression cannot be undone by a setting that failed to apply.
--
-- Rewritten from the deployed definition rather than retyped: the ONLY
-- occurrence of current_date in any of these seven is the default itself —
-- verified, zero uses in any body — so the substitution cannot touch logic, and
-- the bodies (including their comments) are carried across byte for byte.
-- -----------------------------------------------------------------------------
do $ist$
declare
  r      record;
  v_new  text;
  v_done int := 0;
begin
  for r in
    select p.oid, p.proname, pg_get_functiondef(p.oid) as def
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prokind = 'f'
       and pg_get_function_arguments(p.oid) like '%DEFAULT CURRENT_DATE%'
  loop
    if (length(r.def) - length(replace(lower(r.def), 'current_date', ''))) <> 12 then
      raise exception
        '%: current_date appears more than once — a body use would change meaning, refusing',
        r.proname;
    end if;

    v_new := replace(r.def, 'DEFAULT CURRENT_DATE',
                     'DEFAULT (now() AT TIME ZONE ''Asia/Kolkata'')::date');
    execute v_new;
    v_done := v_done + 1;
  end loop;

  if v_done = 0 then
    raise exception 'no function took its default from current_date — expected seven';
  end if;
  raise notice 'moved % function default(s) onto the Indian calendar day', v_done;
end
$ist$;


-- -----------------------------------------------------------------------------
-- renew_lease announces itself, so the INSERT guard above can tell the one
-- legitimate writer of renewed_from_lease_id from every other caller.
--
-- set_config(..., true) is transaction-local: it is gone on commit or rollback,
-- so it cannot leak into the next statement on a pooled connection.
-- -----------------------------------------------------------------------------
do $renew$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'renew_lease';

  v_new := replace(
    v_old,
    '  insert into public.leases (',
    E'  perform set_config(''app.lease_renewal'', ''1'', true);\n\n  insert into public.leases ('
  );

  if v_new = v_old then
    raise exception 'renew_lease: insert not found — refusing to leave renewals broken';
  end if;

  execute v_new;
end
$renew$;


-- -----------------------------------------------------------------------------
-- Privileges for the new helpers. lease_predecessor_floor is read by
-- generate_rent_dues, which runs as service_role; enforce_actor_column is only
-- ever reached as a trigger, so it needs no grant at all beyond the owner's.
-- -----------------------------------------------------------------------------
revoke all on function public.lease_predecessor_floor(uuid) from public;
do $grants$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to service_role';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to authenticated';
  end if;
end
$grants$;
