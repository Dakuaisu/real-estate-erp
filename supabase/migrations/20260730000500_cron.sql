-- =============================================================================
-- 20260730000500_cron.sql
-- Scheduled jobs (Build Spec Section 6 + 7.4). pg_cron only — no Celery/RQ/Redis
-- or any external scheduler (Section 2).
--
--   rent-dues-daily              REQUIRED. Generates each active lease's period
--                                on its due_day (Section 6).
--   expected-dates-resolve-daily OPTIONAL. Logs kept/missed outcomes for elapsed
--                                expected payment dates (Section 7.4).
--
-- Ordering matters: resolution runs BEFORE generation on the same night. If a
-- new period were generated first, a tenant who had actually cleared their
-- balance by their expected date would be recorded as 'missed' purely because
-- the next month's rent had just been created.
--
-- Schedules are in UTC (pg_cron always is); the SQL passes the Indian calendar
-- date explicitly so job behaviour does not depend on the session timezone.
--   19:00 UTC = 00:30 IST  resolve outcomes
--   19:30 UTC = 01:00 IST  generate rent dues
--
-- Enable pg_cron first: Supabase Dashboard -> Database -> Extensions -> pg_cron.
-- This migration is a no-op (with a NOTICE) if the extension is not enabled, so
-- a fresh `supabase db reset` never fails on it.
-- =============================================================================

do $$
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice '--------------------------------------------------------------';
    raise notice 'pg_cron is not enabled — scheduled jobs were NOT installed.';
    raise notice 'Enable it (Dashboard -> Database -> Extensions -> pg_cron),';
    raise notice 'then re-run this migration file.';
    raise notice 'The app still works without it: the follow-up list is computed';
    raise notice 'live. You would just have to generate rent dues by hand:';
    raise notice '  select public.generate_rent_dues();';
    raise notice '--------------------------------------------------------------';
    return;
  end if;

  if exists (select 1 from cron.job where jobname = 'expected-dates-resolve-daily') then
    perform cron.unschedule('expected-dates-resolve-daily');
  end if;

  perform cron.schedule(
    'expected-dates-resolve-daily',
    '0 19 * * *',
    $job$select public.resolve_expected_payment_dates((now() at time zone 'Asia/Kolkata')::date);$job$
  );

  if exists (select 1 from cron.job where jobname = 'rent-dues-daily') then
    perform cron.unschedule('rent-dues-daily');
  end if;

  perform cron.schedule(
    'rent-dues-daily',
    '30 19 * * *',
    $job$select public.generate_rent_dues((now() at time zone 'Asia/Kolkata')::date);$job$
  );

  raise notice 'Scheduled jobs installed: rent-dues-daily, expected-dates-resolve-daily';
end $$;
