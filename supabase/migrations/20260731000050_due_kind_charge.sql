-- =============================================================================
-- 20260731000050_due_kind_charge.sql
--
-- Adds 'charge' to due_kind, and nothing else.
--
-- It has a migration file to itself on purpose. Postgres will not let a new enum
-- value be USED in the same transaction that adds it, and the Supabase CLI wraps
-- each migration file in one transaction — so the ALTER has to land and commit
-- before anything can insert, compare or default to 'charge'. Everything that
-- does is in 20260731000400_charges.sql.
--
-- AFTER 'electricity' is deliberate. Enum sort order is declaration order, and
-- the FIFO walk orders by kind, so a part payment settles rent first, then
-- electricity, then other charges.
-- =============================================================================

alter type due_kind add value if not exists 'charge' after 'electricity';
