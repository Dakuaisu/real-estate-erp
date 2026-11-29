-- =============================================================================
-- 20260822000760_charges_follow_reminders.sql
--
-- Three places still ask "has this month's RENT been billed?" by looking for a
-- rent_dues row of kind 'rent'. 20260822000800 deletes every one of those rows
-- and nothing raises them again, so from that moment all three questions answer
-- "no" for every lease, for ever. Two are cosmetic. One is not.
--
-- THE ONE THAT IS NOT: raise_new_charge_first_month.
--
-- When somebody adds a recurring charge to a lease — CAM, maintenance, parking —
-- that trigger raises its first month immediately, but only if the current month
-- has already been billed. That guard exists for a good reason (20260731000400:
-- a charge line on an unbilled month reads as arrears for half a tenancy), and
-- it is written as a lookup for this month's rent due.
--
-- After 000800 the guard can never pass. Adding a CAM charge in the middle of a
-- month would silently raise nothing, and the line would not appear until the
-- next nightly run — a month later. Nobody would see an error; the charge would
-- simply be absent from the month it was created in. For a portfolio whose
-- billing is CAM and electricity, that is the main path through the app.
--
-- THE TWO THAT ARE COSMETIC, BUT ONLY JUST: sync_electricity_due and
-- raise_charge_for_month both copy the rent line's due date so that every line
-- for a month falls due on the same day and the FIFO walk sees a stable order.
-- Failing that lookup they derive the date from the lease's due_day, which
-- normally lands on the same day anyway — so nothing looks wrong.
--
-- It stops landing on the same day the moment due_day is edited. A reminder
-- keeps the due date it was raised with (deliberately — see the CASE 6
-- regression in 01_fifo_allocation_test.sql), so after an edit a newly entered
-- reading falls due on the NEW day while the rent month it belongs beside still
-- falls due on the old one. The two lines then sort apart in the FIFO walk and
-- age separately on the follow-up list.
--
-- ALL THREE ARE PATCHED, NOT RESTATED, and that is not a preference:
--   * sync_electricity_due was rewritten by 20260804000500 and patched again by
--     20260808000900 (never before the tenancy start).
--   * raise_charge_for_month was rewritten by 20260808000500 and patched by
--     20260808000900.
--   * raise_new_charge_first_month has never been rewritten, but the IST sweep
--     at 20260808000600:363-390 rewrote the current_date inside it.
-- Restating any of them from its .sql file would revert those fixes.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The electricity line falls due with its rent month.
-- -----------------------------------------------------------------------------
do $elec$
declare
  v_old  text;
  v_from constant text :=
       E'  select rd.due_date into v_due_date\n'
    || E'    from public.rent_dues rd\n'
    || E'   where rd.lease_id = new.lease_id\n'
    || E'     and rd.period_start = new.period_start\n'
    || E'     and rd.kind = \'rent\';';
  v_to   constant text :=
       E'  select rp.due_date into v_due_date\n'
    || E'    from public.rent_periods rp\n'
    || E'   where rp.lease_id = new.lease_id\n'
    || E'     and rp.period_start = new.period_start;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'sync_electricity_due';

  if position('rent_periods' in v_old) > 0 then
    raise notice 'sync_electricity_due already follows the reminders; nothing to do';
  elsif position(v_from in v_old) = 0 then
    raise exception
      'sync_electricity_due: the rent due-date lookup was not found - refusing to guess.';
  else
    execute replace(v_old, v_from, v_to);
  end if;
end
$elec$;


-- -----------------------------------------------------------------------------
-- 2. The charge line falls due with its rent month.
--
-- Same change, different whitespace: this function indents its from/where at two
-- spaces where sync_electricity_due indents at four. Matched on its own text
-- rather than assumed identical, for the reason 20260808000900 gives — a replace
-- that silently matches nothing is the failure mode to design against.
-- -----------------------------------------------------------------------------
do $charge$
declare
  v_old  text;
  v_from constant text :=
       E'  select rd.due_date into v_due_date\n'
    || E'  from public.rent_dues rd\n'
    || E'  where rd.lease_id = c.lease_id\n'
    || E'    and rd.period_start = p_period_start\n'
    || E'    and rd.kind = \'rent\';';
  v_to   constant text :=
       E'  select rp.due_date into v_due_date\n'
    || E'  from public.rent_periods rp\n'
    || E'  where rp.lease_id = c.lease_id\n'
    || E'    and rp.period_start = p_period_start;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'raise_charge_for_month';

  if position('rent_periods' in v_old) > 0 then
    raise notice 'raise_charge_for_month already follows the reminders; nothing to do';
  elsif position(v_from in v_old) = 0 then
    raise exception
      'raise_charge_for_month: the rent due-date lookup was not found - refusing to guess.';
  else
    execute replace(v_old, v_from, v_to);
  end if;
end
$charge$;


-- -----------------------------------------------------------------------------
-- 3. "Has this month been billed?" means "was a rent month raised?"
--
-- The guard keeps its meaning exactly: do not raise a charge line onto a month
-- the system has not billed yet. What changed is where that fact now lives.
-- -----------------------------------------------------------------------------
do $newcharge$
declare
  v_old  text;
  v_from constant text :=
       E'     and exists (\n'
    || E'       select 1 from public.rent_dues rd\n'
    || E'       where rd.lease_id = new.lease_id\n'
    || E'         and rd.period_start = v_this_month\n'
    || E'         and rd.kind = \'rent\'\n'
    || E'     )';
  v_to   constant text :=
       E'     and exists (\n'
    || E'       select 1 from public.rent_periods rp\n'
    || E'       where rp.lease_id = new.lease_id\n'
    || E'         and rp.period_start = v_this_month\n'
    || E'     )';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'raise_new_charge_first_month';

  if position('rent_periods' in v_old) > 0 then
    raise notice 'raise_new_charge_first_month already follows the reminders; nothing to do';
  elsif position(v_from in v_old) = 0 then
    raise exception
      'raise_new_charge_first_month: the billed-month guard was not found - refusing to guess.';
  else
    execute replace(v_old, v_from, v_to);
  end if;
end
$newcharge$;


-- -----------------------------------------------------------------------------
-- 4. Prove it. If any of the three still reads rent_dues for a rent row,
--    20260822000800 is about to delete the ground under it.
-- -----------------------------------------------------------------------------
do $verify$
declare
  v_bad text[];
begin
  select array_agg(p.proname order by p.proname) into v_bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('sync_electricity_due',
                       'raise_charge_for_month',
                       'raise_new_charge_first_month')
     and pg_get_functiondef(p.oid) like '%kind = ''rent''%';

  if v_bad is not null then
    raise exception
      'still looking for a rent due after the repoint: %. 20260822000800 must not run.',
      array_to_string(v_bad, ', ');
  end if;
end
$verify$;
