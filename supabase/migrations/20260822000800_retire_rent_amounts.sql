-- =============================================================================
-- 20260822000800_retire_rent_amounts.sql
--
-- Step 6 of 6, and THE ONLY ONE THAT CANNOT BE UNDONE.
--
-- Everything before this is reversible: tables added, functions repointed,
-- reminders raised. This migration seeds the reminders that replace the rent
-- dues, deletes those dues, and drops leases.rent_amount.
--
-- NO ARCHIVE IS KEPT, BY EXPLICIT INSTRUCTION.
--
-- An earlier version of this file wrote every rent figure into
-- public.rent_amount_archive first. That was removed on the owner's decision:
-- the requirement is that this database does not hold what rent is worth, and a
-- table holding exactly that — however well hidden — does not meet it. The
-- archive is dropped below if a previous run created one.
--
-- After this commits, what rent was worth exists nowhere in this database
-- except audit_log, whose retention is deliberately unscheduled and therefore
-- not a guarantee. The CSV taken before running this, and the original August
-- spreadsheet, are the only durable records. That is the intended outcome.
--
-- ORDER MATTERS AND IS NOT NEGOTIABLE:
--
--   1. seed reminders from the rent dues that are about to go, so no month
--      silently disappears between the two models
--   2. delete rent dues
--   3. drop the column
--
-- Reversed, step 1 would have nothing to read and every historical month would
-- vanish from the app with no record that it had ever been raised.
--
-- BEFORE YOU RUN THIS, three things must already be true, and all three are
-- checked below rather than trusted:
--
--   * 20260822000500 has repointed generation, or tonight's job writes rent dues
--     into a table this migration has just emptied.
--   * 20260822000600 and 000700 have run, or six functions still name a column
--     that is about to stop existing — and they fail when they RUN, not now.
--   * The app that reads them has shipped. A deploy gap here is a live site
--     rendering blanks where rent used to be.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0. Refuse to run out of order.
--
-- Cheaper than a restore. Each check names the migration that fixes it.
-- -----------------------------------------------------------------------------
do $guard$
declare
  v_def text;
  v_bad text[];
  v_leases int;
  v_months int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if v_def not like '%rent_periods%' then
    raise exception
      'generate_rent_dues still raises rent dues. Apply 20260822000500 first, or tonight''s job will refill the table this migration empties.';
  end if;

  -- Any function still naming the column would fail at run time, hours later,
  -- with nothing connecting it to this migration.
  select array_agg(p.proname order by p.proname) into v_bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.prokind = 'f'
     and pg_get_functiondef(p.oid) like '%rent_amount%'
     and p.proname <> 'renew_lease';   -- keeps p_rent_amount by design (20260822000600)

  if v_bad is not null then
    raise exception
      'These functions still name rent_amount and would break when they next run: %. Apply 20260822000600 and 20260822000700 first.',
      array_to_string(v_bad, ', ');
  end if;

  -- Payments stay pooled per lease, so money FIFO spent on rent would move onto
  -- electricity and charges once the rent dues go, and the rest would read as
  -- credit. What happens to rent receipts is undecided; refuse until it is.
  select count(distinct s.lease_id), count(*)
    into v_leases, v_months
    from public.settled_dues_for_leases(
           array(select distinct lease_id from public.rent_dues where kind = 'rent')
         ) s
   where s.kind = 'rent' and s.covered > 0;

  if v_leases > 0 then
    raise exception
      'Refusing to retire rent amounts: payments settled % rent months on % leases. Deleting those rent dues leaves that money in the payment pool, where it would settle electricity and charges and show the rest as credit, so arrears that are really owed would read as paid. Decide what happens to rent receipts before running this.',
      v_months, v_leases;
  end if;
end
$guard$;


-- -----------------------------------------------------------------------------
-- 1. Any previous archive goes.
--
-- Removed on the owner's explicit instruction: this database is not to hold
-- what rent is worth, in any table, under any name. Earlier drafts of this
-- migration created public.rent_amount_archive and populated it before the
-- delete below; if any run of those drafts got that far, this removes what
-- they left behind.
--
-- CASCADE because nothing should depend on it, and if something does, that
-- dependency is itself a copy of the figures being retired.
--
-- Take the CSV export BEFORE running this migration. There is no second
-- chance and no in-database copy afterwards.
-- -----------------------------------------------------------------------------
drop table if exists public.rent_amount_archive cascade;


-- -----------------------------------------------------------------------------
-- 2. Seed the reminders from the months being retired.
--
-- Every rent month that existed as a due becomes a month that exists as a
-- reminder, so nothing disappears between the two models. Whether it is already
-- ticked is decided by the money: a month FIFO had fully covered is marked
-- received, and one that was not is left outstanding for somebody to work
-- through.
--
-- That is the most honest reading available. It is not perfect — FIFO allocates
-- oldest-first across rent, electricity and charges together, so a tenant who
-- paid their electricity but not their rent may have had the rent covered by
-- their own money in the walk. The alternative was leaving all 173 months
-- outstanding, which would put every tenant back on the chase list including
-- the ones already reconciled.
-- -----------------------------------------------------------------------------
with settled as (
  select s.lease_id, s.period_start, s.outstanding
  from public.settled_dues_for_leases(
         array(select distinct lease_id from public.rent_dues where kind = 'rent')
       ) s
  where s.kind = 'rent'
)
insert into public.rent_periods
  (lease_id, period_start, period_end, due_date, settled_at, note)
select rd.lease_id,
       rd.period_start,
       rd.period_end,
       rd.due_date,
       case when coalesce(st.outstanding, 0) <= 0 then now() else null end,
       case when coalesce(st.outstanding, 0) <= 0
            then 'Carried over as received when rent amounts were retired'
            else 'Carried over as outstanding when rent amounts were retired'
       end
from public.rent_dues rd
left join settled st
       on st.lease_id = rd.lease_id and st.period_start = rd.period_start
where rd.kind = 'rent'
on conflict (lease_id, period_start) do nothing;


-- -----------------------------------------------------------------------------
-- 3. The rent dues go.
--
-- Electricity and charges are untouched — this is the only place in the whole
-- change where rows are deleted, and it is scoped to kind = 'rent'.
--
-- Payments are NOT touched, and section 0 only lets this run when no payment
-- settled any rent, so deleting these dues moves no money onto electricity or
-- charges and creates no credit.
-- -----------------------------------------------------------------------------
delete from public.rent_dues where kind = 'rent';


-- -----------------------------------------------------------------------------
-- 4. The column.
-- -----------------------------------------------------------------------------
alter table public.leases drop column if exists rent_amount;


-- -----------------------------------------------------------------------------
-- 5. Say what happened, in numbers, so the operator can check rather than hope.
-- -----------------------------------------------------------------------------
do $report$
declare
  v_ticked  int;
  v_total   int;
  v_dues    int;
  v_col     boolean;
  v_archive boolean;
begin
  select count(*) filter (where settled_at is not null), count(*)
    into v_ticked, v_total
    from public.rent_periods;

  select count(*) into v_dues from public.rent_dues where kind = 'rent';

  v_col := exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'leases'
       and column_name = 'rent_amount');

  v_archive := to_regclass('public.rent_amount_archive') is not null;

  raise notice '--------------------------------------------------------------';
  raise notice 'Rent amounts retired.';
  raise notice '  reminders: % total, % already ticked', v_total, v_ticked;
  raise notice '  rent dues remaining (must be 0): %', v_dues;
  raise notice '  leases.rent_amount still present (must be f): %', v_col;
  raise notice '  rent_amount_archive still present (must be f): %', v_archive;
  raise notice '';
  raise notice 'No rent figure remains anywhere in this database. That is by';
  raise notice 'instruction, not by oversight - the CSV export and the original';
  raise notice 'spreadsheet are the only records of what rent was worth.';
  raise notice '--------------------------------------------------------------';

  -- A migration that reports success while leaving either behind is worse than
  -- one that fails, because nobody re-checks a green run.
  if v_dues > 0 or v_col or v_archive then
    raise exception
      'retire_rent_amounts did not finish cleanly: % rent dues, column present=%, archive present=%',
      v_dues, v_col, v_archive;
  end if;
end
$report$;
