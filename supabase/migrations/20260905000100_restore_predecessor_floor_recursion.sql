-- =============================================================================
-- 20260905000100_restore_predecessor_floor_recursion.sql
--
-- Restores the recursive renewal-chain walk to lease_predecessor_floor, and
-- puts both billing helpers back on invoker rights. 20260822000750 changed both
-- of these silently, believing it was preserving them.
--
-- WHAT WENT WRONG. 20260808000600 §5 made lease_predecessor_floor walk the whole
-- renewal chain with `with recursive`, depth-capped at 50, to close a
-- double-billing bug it had reproduced:
--
--     September on A              : 50000.00
--     B rent rows (expect 0)      : 0
--     predecessor floor for C     : NULL   <<< floor lost
--     September rows across chain : 2      <<< double billed
--
-- Renew twice inside one calendar month — a re-sign corrected a few days later,
-- which is ordinary — and the MIDDLE agreement never gets billed at all. A
-- one-hop floor looks only at that middle agreement, finds nothing, and
-- max() over no rows is NULL. greatest() then ignores the NULL (see below), so
-- the floor does not merely soften, it disappears, and the grandchild agreement
-- is free to re-raise a month its grandparent already covered.
--
-- 20260822000750 had to repoint these two functions from rent_dues at
-- rent_periods, which was correct and necessary. But it restated them from the
-- 20260808000400 source text rather than patching the deployed catalog, and
-- 000400's text is the ONE-HOP version — 000600 had superseded it two files
-- later. The recursion was reverted as a side effect, with nothing to catch it:
-- the assertion that guards this behaviour
-- (08_regression_test.sql, "the floor survives an unbilled agreement in the
-- chain") was itself failing for an unrelated reason at the time, so the suite
-- never got far enough to report it.
--
-- Its header states the belief that caused this:
--
--     "Kept SECURITY DEFINER / STABLE / search_path exactly as 20260808000600
--      left [them]"
--
-- Neither half is true. 20260808000400, 000500 and 000600 all define these two
-- as plain `stable` — invoker rights — and none of them has ever carried
-- SECURITY DEFINER. So 20260822000750 did not keep a property; it introduced
-- one, and reverted the recursion while believing it was preserving it.
--
-- TWO THINGS ARE PUT BACK, THEREFORE.
--
-- 1. The recursive walk, reading rent_periods. The 000600 body is reproduced
--    exactly, with `rent_dues rd ... and rd.kind = 'rent'` replaced by
--    `rent_periods rp` — rent has carried no amount and no kind since
--    20260822000800, and the reminder's period_start is now the record of what
--    a lease has been billed. The depth cap of 50 is kept: get_lease_deposit
--    has walked this same chain recursively since 20260804000200 with the same
--    cap, so a cycle introduced by hand cannot loop for ever.
--
-- 2. Invoker rights. SECURITY DEFINER on lease_predecessor_floor is not
--    harmless: EXECUTE has been granted to `authenticated` since 20260808000600
--    (deliberately — as an invoker-rights function, RLS still applied to
--    everything it read). Made SECURITY DEFINER, that same grant lets any
--    signed-in user pass ANY lease id and learn a date about a lease RLS would
--    otherwise hide. Restoring `stable` closes that without touching the grant.
--
--    This costs generation nothing: generate_rent_dues is itself SECURITY
--    DEFINER (prosecdef = t, verified in the built catalog), so calls made from
--    inside it already run with the definer's rights, exactly as they did for
--    the fourteen migrations before 20260822000750.
--
-- WHY greatest() HIDES THIS RATHER THAN RAISING. `greatest()` and `least()`
-- IGNORE NULLs — the property 20260804000900's due-date clamp relies on, and the
-- reason this defect is silent in both directions. A lost floor does not throw,
-- does not warn, and does not appear in rent_generation_health; it shows up as
-- a tenant billed twice for one month across two agreements, on two different
-- lease rows, where no unique index can see it.
--
-- SAFE TO RE-APPLY. Both are plain `create or replace` against a known body —
-- no pg_get_functiondef anchor, nothing to fail to match on a second run.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The floor: walk the whole chain again, over rent_periods.
-- -----------------------------------------------------------------------------
create or replace function public.lease_predecessor_floor(p_lease_id uuid)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  with recursive chain as (
    select l.renewed_from_lease_id as lease_id, 1 as depth
      from public.leases l
     where l.id = p_lease_id
       and l.renewed_from_lease_id is not null
    union all
    select l.renewed_from_lease_id, c.depth + 1
      from chain c
      join public.leases l on l.id = c.lease_id
     where l.renewed_from_lease_id is not null
       and c.depth < 50
  )
  select (max(rp.period_start) + interval '1 month')::date
    from public.rent_periods rp
   where rp.lease_id in (select lease_id from chain);
$$;


comment on function public.lease_predecessor_floor(uuid) is
  'The month after the last month raised anywhere in this agreement''s renewal chain. The chain is walked recursively, depth-capped at 50, so the floor survives an ancestor that was never billed. NULL when nothing above it has been raised. Reads rent_periods since 20260822000750; recursive again since 20260905000100, which undid the single hop 20260822000750 had reintroduced.';


-- -----------------------------------------------------------------------------
-- 2. The anchor: unchanged in behaviour, back on invoker rights.
--
-- Restated here only to drop SECURITY DEFINER. The body is 20260822000750's,
-- which correctly reads rent_periods; nothing about what it computes changes.
-- -----------------------------------------------------------------------------
create or replace function public.lease_billing_anchor(
  p_lease_id uuid, p_start_date date, p_renewed_from uuid
)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  select greatest(
           coalesce(
             (select min(rp.period_start) from public.rent_periods rp
               where rp.lease_id = p_lease_id),
             date_trunc('month', p_start_date)::date
           ),
           public.lease_predecessor_floor(p_lease_id)
         );
$$;


comment on function public.lease_billing_anchor(uuid, date, uuid) is
  'The earliest month generation may raise for this agreement: its own first raised month, or its start month if it has none, and never earlier than lease_predecessor_floor — which walks the WHOLE renewal chain, not one hop. p_renewed_from is vestigial and ignored.';


-- -----------------------------------------------------------------------------
-- 3. Grants, restated because `create or replace` does not reset them and a
--    reader should not have to go back three files to see who may call these.
--    Identical to what 20260808000600 established.
-- -----------------------------------------------------------------------------
revoke all on function public.lease_predecessor_floor(uuid) from public;
revoke all on function public.lease_billing_anchor(uuid, date, uuid) from public;

do $g$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to service_role';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to authenticated';
  end if;
end
$g$;


-- -----------------------------------------------------------------------------
-- 4. Prove it, here, rather than trusting the suite to be run.
--
-- Builds the exact shape that lost the floor — A renewed to B renewed to C, all
-- inside one month, B never billed — asserts the floor survives it, and rolls
-- the fixture back. A `create or replace` that silently reverted the recursion
-- is what this file exists to undo; it should not be possible to apply this
-- file and still have a one-hop floor.
--
-- THE FIXTURE IS ROLLED BACK BY A SUBTRANSACTION, not by DELETEs. Deleting the
-- rows leaves the audit_log rows their triggers wrote, so a migration that
-- claims to touch nothing would still add fifteen entries to the one table this
-- system keeps as evidence. Raising inside an inner block unwinds the writes
-- and the audit rows together; v_floor survives it because plpgsql variables
-- are not transactional, so the assertions run afterwards on a clean database.
-- -----------------------------------------------------------------------------
do $verify$
declare
  v_month date := date_trunc('month', (now() at time zone 'Asia/Kolkata')::date)::date;
  v_floor date;
begin
  begin
    declare
      v_prop uuid; v_unit uuid; v_ten uuid;
      v_a uuid; v_b uuid; v_c uuid;
    begin
      insert into public.properties (name, type, address)
      values ('_floor_check', 'residential', '1 Verify Road') returning id into v_prop;
      insert into public.units (property_id, label) values (v_prop, 'V1') returning id into v_unit;
      insert into public.tenants (name, phone)
      values ('_floor_check', '+919990099999') returning id into v_ten;

      insert into public.leases (unit_id, tenant_id, due_day, start_date, status)
      values (v_unit, v_ten, 5, v_month, 'active') returning id into v_a;

      -- A is billed for this month; B and C are not billed at all.
      insert into public.rent_periods (lease_id, period_start, period_end, due_date)
      values (v_a, v_month,
              (v_month + interval '1 month' - interval '1 day')::date,
              (v_month + 4));

      -- CLOSE BEFORE OPENING, both times. leases_one_active_per_unit is a
      -- PARTIAL unique index and partial indexes cannot be DEFERRABLE, which is
      -- why renew_lease ends the outgoing agreement before inserting its
      -- successor. The same order is forced here.
      update public.leases
         set status = 'ended', renewal_status = 'renewed', end_date = (v_month + 13)
       where id = v_a;
      insert into public.leases (unit_id, tenant_id, due_day, start_date, status,
                                 renewed_from_lease_id)
      values (v_unit, v_ten, 5, (v_month + 14), 'active', v_a) returning id into v_b;

      update public.leases
         set status = 'ended', renewal_status = 'renewed', end_date = (v_month + 19)
       where id = v_b;
      insert into public.leases (unit_id, tenant_id, due_day, start_date, status,
                                 renewed_from_lease_id)
      values (v_unit, v_ten, 5, (v_month + 20), 'active', v_b) returning id into v_c;

      v_floor := public.lease_predecessor_floor(v_c);
    end;

    -- Unwind the fixture and every audit row it caused.
    raise exception using errcode = 'ZZ000', message = '__fixture_rollback__';
  exception when sqlstate 'ZZ000' then
    if sqlerrm <> '__fixture_rollback__' then raise; end if;
  end;

  if v_floor is null then
    raise exception
      'lease_predecessor_floor is still one-hop: the floor vanished across an unbilled middle agreement';
  end if;

  if v_floor <> (v_month + interval '1 month')::date then
    raise exception 'lease_predecessor_floor returned %, expected %',
      v_floor, (v_month + interval '1 month')::date;
  end if;

  raise notice 'lease_predecessor_floor walks the full renewal chain';
end
$verify$;
