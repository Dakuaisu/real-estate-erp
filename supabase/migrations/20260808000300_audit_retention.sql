-- =============================================================================
-- 20260808000300_audit_retention.sql
--
-- A way to prune audit_log. Deliberately NOT scheduled.
--
-- audit_log is written by triggers on fourteen of the fifteen tables, each row
-- carrying a full before/after jsonb copy, and 20260804000600 added rent_dues —
-- the largest table in the system, which gains a row per lease per month from
-- the nightly job, every one of which writes a second row here. Nothing in the
-- application reads any of it, by an explicit decision recorded in
-- ASSUMPTIONS.md; that decision is not reopened here. What it did not cover is
-- growth, and there is no retention policy, no partitioning and no archival
-- anywhere in this schema. Left alone it becomes the largest table in the
-- database and the slowest part of every backup and restore.
--
-- WHY THIS MIGRATION DOES NOT SCHEDULE ANYTHING
--
-- How long an Indian rent-collection business must keep its records is a legal
-- question with a specific answer, and it is not one this file can guess. A
-- migration that silently began deleting financial audit history on a period
-- nobody agreed would be a worse bug than the growth it fixes — and unlike the
-- growth, it would not be recoverable.
--
-- So: the function exists, it is tested, and it does nothing until somebody
-- schedules it. Agree the period with whoever answers for the books, then run
-- the one statement at the bottom of this file.
--
-- Consider archiving rather than deleting. `copy (select …) to …` into cold
-- storage before the delete costs almost nothing at this size and turns an
-- irreversible decision into a reversible one.
-- =============================================================================

create or replace function public.prune_audit_log(p_keep_months int)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_cutoff  timestamptz;
  v_deleted int;
begin
  -- A floor, not a default. Somebody typing 0 or a negative into a scheduled
  -- job would empty the table in one statement; refusing anything under a year
  -- makes that a typo rather than a disaster, and no plausible retention policy
  -- for financial records is shorter.
  if p_keep_months is null or p_keep_months < 12 then
    raise exception 'prune_audit_log: refusing to keep less than 12 months (asked for %)', p_keep_months
      using errcode = '22023';
  end if;

  v_cutoff := (now() at time zone 'Asia/Kolkata')::date - (p_keep_months || ' months')::interval;

  delete from public.audit_log where created_at < v_cutoff;
  get diagnostics v_deleted = row_count;

  raise notice 'prune_audit_log: removed % rows written before %', v_deleted, v_cutoff::date;
  return v_deleted;
end;
$$;

comment on function public.prune_audit_log(int) is
  'Deletes audit_log rows older than p_keep_months (minimum 12). Not scheduled by any migration — the retention period is a legal decision, not a technical one. Archive before deleting if there is any doubt.';

-- Nobody with a browser session, ever. This is a maintenance operation.
revoke all on function public.prune_audit_log(int) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.prune_audit_log(int) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function public.prune_audit_log(int) from authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.prune_audit_log(int) to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- To turn it on, once the period is agreed. Seven years is a common answer for
-- Indian financial records; confirm it rather than inherit it from this comment.
--
--   select cron.schedule(
--     'audit-log-prune-monthly',
--     '0 20 1 * *',                      -- 01:30 IST on the 1st, after the nightly jobs
--     $job$select public.prune_audit_log(84);$job$
--   );
--
-- And to see what it would remove before committing to it:
--
--   select date_trunc('month', created_at) as month, count(*), pg_size_pretty(sum(pg_column_size(audit_log.*)))
--   from public.audit_log group by 1 order by 1;
-- -----------------------------------------------------------------------------
