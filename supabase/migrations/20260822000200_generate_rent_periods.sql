-- =============================================================================
-- 20260822000200_generate_rent_periods.sql
--
-- Step 2 of 5. The nightly job stops raising a rent DUE and starts raising a
-- rent REMINDER. Electricity and charges are untouched.
--
-- PATCHED IN THE CATALOG, NOT RESTATED FROM SOURCE, and this is not a style
-- choice. generate_rent_dues has been rewritten in place four times since its
-- last full definition in 20260808000400:
--
--   20260808000500:300-327  the p_from branch keeps the billing anchor
--   20260808000600:216-238  the cursor widened to ended-but-renewed agreements
--   20260808000700:73-96    that predicate narrowed to renewal_status='renewed'
--   20260808000800:50-70    the renewal branch
--
-- A `create or replace` from the .sql file would revert all four silently, and
-- nothing in the suite would catch it — the same trap 20260810000100:398-403
-- records for get_tenant_statement. So: two surgical replacements, each guarded
-- by an anchor that raises if the text it expects is gone.
--
-- WHAT IS DELIBERATELY LEFT ALONE
--
--   `v_new_rent := found;` and the `if i = 0 or v_new_rent then` gate below it.
--   Recurring charges are raised INSIDE the rent loop, and whether a back-filled
--   month gets its charges depends on that boolean. Re-pointing the insert
--   without preserving it would stop charge back-fill for missed months — a
--   silent failure that would only surface as missing money weeks later.
--
--   The advisory lock, the billing anchor, the due-date clamp to start_date and
--   the not-yet-due skip. A reminder still belongs to a month and still has a
--   day it is expected on; none of that logic was about the amount.
--
--   The function's NAME. The cron job body is a string resolved at run time
--   (20260730000500:57) and the grants are keyed to the name
--   (20260804000100:214-230). Renaming it to match what it now does would cost
--   more than the inaccuracy is worth.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The cursor stops selecting the rent amount.
--
-- Done here rather than in 20260822000400 because that migration DROPS
-- leases.rent_amount, and a function still naming a dropped column fails at run
-- time, not at drop time — the nightly job would simply stop, at 01:00, with
-- nobody watching.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text := E'    select l.id, l.rent_amount, l.due_day, l.start_date, l.end_date,';
  v_to   constant text := E'    select l.id, l.due_day, l.start_date, l.end_date,';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception
      'generate_rent_dues: the cursor select list was not found — refusing to guess. Re-derive the replacement before re-running.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$gen$;


-- -----------------------------------------------------------------------------
-- 2. The insert becomes a reminder.
--
-- rent_periods has one unique key on (lease_id, period_start) rather than
-- rent_dues' three-column (lease_id, period_start, kind), so the ON CONFLICT
-- loses its partial-index predicate. `found` is still set by the INSERT the same
-- way, which is what keeps the charge gate below working.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text :=
       E'      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, \'rent\')\n'
    || E'      on conflict (lease_id, period_start) where kind = \'rent\' do nothing;';
  v_to   constant text :=
       E'      insert into public.rent_periods (lease_id, period_start, period_end, due_date)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due)\n'
    || E'      on conflict (lease_id, period_start) do nothing;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception
      'generate_rent_dues: the rent insert was not found — refusing to leave generation writing dues. Re-derive the replacement before re-running.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$gen$;

comment on function public.generate_rent_dues(date, int, date) is
  'Nightly job. Raises a rent REMINDER (public.rent_periods) for every month in the look-back window whose due date has passed and which is not already raised, and raises the active recurring charges for those months as rent_dues. Since 20260822000200 it does not price rent — the amount is not held by this system. Idempotent via rent_periods_lease_period_uk.';


-- -----------------------------------------------------------------------------
-- 3. The owner's "rent is not being raised" banner looks in the new place.
--
-- rent_generation_health is the only signal anybody gets that the nightly job
-- has stopped — RentGenerationNotice on the home screen. Left pointing at
-- rent_dues it would report every lease as un-raised for ever, which is the
-- worst kind of broken alarm: one that cries wolf until it is ignored.
--
-- Patched rather than restated for the same reason as above; this function has
-- been rewritten in the catalog by 20260808000600, 000700 and 000800.
-- -----------------------------------------------------------------------------
do $health$
declare
  v_old  text;
  v_new  text;
  v_from constant text :=
       E'      select 1 from public.rent_dues rd\n'
    || E'      where rd.lease_id = l.id\n'
    || E'        and rd.period_start = m.period_start\n'
    || E'        and rd.kind = \'rent\'';
  v_to   constant text :=
       E'      select 1 from public.rent_periods rp\n'
    || E'      where rp.lease_id = l.id\n'
    || E'        and rp.period_start = m.period_start';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position(v_from in v_old) = 0 then
    raise exception
      'rent_generation_health: the missing-rent-row probe was not found — refusing to leave the owner''s only generation alarm pointing at the wrong table.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$health$;
