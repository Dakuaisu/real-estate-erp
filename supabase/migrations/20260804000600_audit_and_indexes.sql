-- =============================================================================
-- 20260804000600_audit_and_indexes.sql
--
-- 1. Half the tables a property_manager can write had no audit trail at all.
-- 2. Nine foreign keys had no supporting index.
-- =============================================================================


-- =============================================================================
-- 1. Audit coverage.
--
-- audit_write() was attached to leases, payments, expected_payment_history,
-- electricity_readings, lease_parties, deposit_entries and lease_charges — and
-- to nothing else. Meanwhile, since 20260730000700 and 20260731000400, a
-- property_manager can create and edit tenants and units, and can raise one-off
-- charge rows on rent_dues. So money could be raised against a tenant, and a
-- tenant's phone number changed, with no record anywhere of who did it.
--
-- That gap matters MORE under the shared-tenant model this system deliberately
-- runs: a tenant is a portfolio-level record that several managers may
-- legitimately edit, so the audit log is the only thing that can attribute a
-- change to the manager who made it. Without it, "who changed this number?" has
-- no answer at all.
--
-- profiles and property_assignments are here because they are the access-control
-- configuration itself — who is staff, what they can reach — which is precisely
-- what an audit trail is for. properties and documents complete the set.
--
-- audit_log itself is excluded, for the obvious reason.
-- =============================================================================
do $$
declare
  t text;
begin
  foreach t in array array[
    'tenants', 'units', 'properties', 'rent_dues',
    'documents', 'property_assignments', 'profiles'
  ]
  loop
    execute format('drop trigger if exists audit_%1$s on public.%1$I', t);
    execute format(
      'create trigger audit_%1$s after insert or update or delete on public.%1$I
         for each row execute function public.audit_write()', t);
  end loop;
end $$;


-- =============================================================================
-- 2. Foreign keys with no supporting index.
--
-- Postgres does not index a referencing column automatically. Every one of these
-- forces a sequential scan of the referencing table when a referenced row is
-- deleted or updated, because the FK's own ON DELETE action has to find the
-- rows pointing at it.
--
-- rent_dues.lease_charge_id is the one that bites in ordinary use: deleting a
-- recurring charge is a routine action on the lease screen, and it scans the
-- largest table in the schema. The eight profiles-referencing ones scan on staff
-- deletion, which is rare but is exactly when nobody wants a surprise.
--
-- All partial, `where … is not null`. Every one of these columns is nullable and
-- mostly used, and the null rows are never the ones being looked up — the FK
-- action searches for a specific id. A partial index is smaller and cheaper to
-- maintain on every insert, which is the cost side of the trade.
-- =============================================================================
create index if not exists rent_dues_lease_charge_id_idx
  on public.rent_dues (lease_charge_id) where lease_charge_id is not null;

create index if not exists payments_logged_by_idx
  on public.payments (logged_by) where logged_by is not null;

create index if not exists documents_uploaded_by_idx
  on public.documents (uploaded_by) where uploaded_by is not null;

create index if not exists audit_log_actor_idx
  on public.audit_log (actor) where actor is not null;

create index if not exists electricity_readings_recorded_by_idx
  on public.electricity_readings (recorded_by) where recorded_by is not null;

create index if not exists deposit_entries_recorded_by_idx
  on public.deposit_entries (recorded_by) where recorded_by is not null;

create index if not exists lease_parties_created_by_idx
  on public.lease_parties (created_by) where created_by is not null;

create index if not exists lease_charges_created_by_idx
  on public.lease_charges (created_by) where created_by is not null;

create index if not exists expected_payment_history_tenant_idx
  on public.expected_payment_history (tenant_id) where tenant_id is not null;
