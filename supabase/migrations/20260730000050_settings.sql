-- =============================================================================
-- 20260730000050_settings.sql
-- Database timezone.
--
-- Everything in this system turns on the word "today": the follow-up list
-- (Section 7.3), overdue detection, and rent-due generation. The team is in
-- India, so `current_date` must mean the Indian calendar date, not UTC —
-- otherwise between 00:00 and 05:30 IST the app would still be showing
-- yesterday's follow-up list.
--
-- Setting it at the database level keeps "today" authoritative on the server:
-- the client never passes a date in, so a phone with a wrong clock cannot skew
-- anyone's follow-up list.
--
-- Takes effect for NEW connections. On Supabase, restart the project (or wait
-- for the pooler to cycle) after the first migration run.
-- =============================================================================

do $$
begin
  execute format('alter database %I set timezone to %L', current_database(), 'Asia/Kolkata');
exception
  when insufficient_privilege then
    raise notice 'Could not set database timezone (insufficient privilege). Set it manually in the Supabase dashboard: Settings -> Database -> timezone = Asia/Kolkata';
end $$;
