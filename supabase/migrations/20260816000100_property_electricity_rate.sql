-- =============================================================================
-- 20260816000100_property_electricity_rate.sql
--
-- Owner decision, 16 August: the electricity rate is a property-wide figure, not
-- a per-tenancy one. Every shop in NB MART is billed at the same Rs 10 a unit,
-- and when the rate moves to Rs 11 it moves for the whole building at once.
--
-- Until now the rate existed only on the lease (20260730000800:71-79), so raising
-- it meant opening every agreement in the building in turn. This adds the figure
-- one level up and makes the building the thing you edit.
--
-- WHAT CHANGES — three things:
--   properties.electricity_rate   the building's default price per unit.
--   cascade_property_electricity_rate()  moves the leases when that figure moves.
--   audit_properties              so the CAUSE of a cascade is on the record.
--
-- WHAT DELIBERATELY DOES NOT CHANGE, and this is the important half:
--
--   electricity_readings.rate_per_unit is NOT TOUCHED, by this migration or by
--   the cascade. A reading snapshots the rate it was charged at, and
--   electricity_readings.amount is `generated always as ((closing - opening) *
--   rate_per_unit)` (20260730000800:99-100), so a month already billed keeps the
--   figure it was billed with for ever. Nothing in the pricing path reads
--   leases.electricity_rate at all — get_lease_balance selects it only to print
--   a caption (20260730000800:319,394) and get_lease_bill never multiplies by it
--   (20260803000600:216). The lease rate is a DEFAULT and a LABEL, and that is
--   exactly why moving it is safe.
--
--   That safety is one line wide. Do not extend this cascade to readings.
--   rate_per_unit is a granted-writable column with no immutability guard
--   (20260730000800:261-271), and sync_electricity_due() does
--   `on conflict ... do update set amount = excluded.amount` (:180-183), so an
--   UPDATE there silently re-prices a settled month. "Rs 10 to Rs 11 everywhere"
--   means everywhere FROM NOW, never backwards. 01_fifo_allocation_test.sql:204
--   states the house rule this follows: an escalation never rewrites an existing
--   period.
--
--   There is no BEFORE INSERT trigger filling the rate onto new leases, on
--   purpose. leases/new/page.tsx:207 sends an explicit NULL when the field is
--   blank, and NULL is a real state meaning "no sub-meter here"
--   (20260730000800:78-79). A trigger that filled it would make a
--   non-metered lease impossible to create through the form — the operator
--   clears the box, the database puts the rate back, and nothing says so. The
--   inheritance is done in the form instead, where the operator can see the
--   figure and delete it. See the companion change to leases/new/page.tsx.
--
-- THE ACCEPTED CONSEQUENCE. The cascade moves only leases that were FOLLOWING
-- the old building rate. A lease deliberately set to something else — a legacy
-- tenant held at an old price, a shared meter on a blended figure — keeps its
-- own value and silently stops tracking the building. That is the safer failure:
-- the alternative flattens a deliberate figure with no record of what it was,
-- and this repo has been bitten by exactly that shape once already, when charge
-- adoption by label re-priced a Rs 25,000 one-off down to Rs 2,000 and was
-- reverted (20260808000700:145-172).
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The column.
--
-- Typed, not a key in type_specific_fields. That jsonb bag is for per-TYPE
-- extras like CAM terms (20260730000100:63-65); this is a number the database
-- has to compare, constrain and cascade on, and it earns a column the same way
-- leases.electricity_rate did.
--
-- NULL carries the same meaning it does on the lease: this building does not
-- sub-meter, so there is no default to inherit.
-- -----------------------------------------------------------------------------
alter table public.properties
  add column if not exists electricity_rate numeric(10, 2);

alter table public.properties drop constraint if exists properties_electricity_rate_chk;
alter table public.properties
  add constraint properties_electricity_rate_chk
  check (electricity_rate is null or electricity_rate >= 0);

comment on column public.properties.electricity_rate is
  'Default price per electricity unit for every lease in this building. NULL means the building is not sub-metered. Changing it cascades to the active leases that were following the old figure; a lease set to its own rate keeps it.';


-- -----------------------------------------------------------------------------
-- 2. Backfill from what the leases already say.
--
-- Derived, not typed in: the building's rate is whichever figure the most of its
-- active leases are already on. On a portfolio where every shop is on one rate
-- that is simply that rate, and it means this migration carries no customer's
-- numbers in it.
--
-- Only where the property has no rate yet, so re-running cannot overwrite a
-- figure an owner has since set by hand.
-- -----------------------------------------------------------------------------
with rate_votes as (
  select u.property_id,
         l.electricity_rate,
         count(*) as leases_on_it,
         row_number() over (
           partition by u.property_id
           order by count(*) desc, l.electricity_rate
         ) as rank
  from public.leases l
  join public.units u on u.id = l.unit_id
  where l.electricity_rate is not null
    and l.status = 'active'
  group by u.property_id, l.electricity_rate
)
update public.properties p
set electricity_rate = v.electricity_rate
from rate_votes v
where v.property_id = p.id
  and v.rank = 1
  and p.electricity_rate is null;


-- -----------------------------------------------------------------------------
-- 3. The cascade.
--
-- Four clauses, and every one of them is load-bearing:
--
--   status = 'active'          An ended tenancy is not re-priced. Readings can
--                              still be recorded against one — the insert policy
--                              tests role and reach, never status
--                              (20260730000800:220-227) — so the closing read
--                              taken after a tenant vacates belongs to the
--                              tenancy that ended, at the price it ended at.
--                              20260804000200:22-26 puts it generally: history
--                              stays true where it happened.
--
--   electricity_rate not null  Never switch sub-metering ON for a lease that has
--                              it off. Without this, the first edit on a
--                              property whose old rate was NULL would match
--                              every non-metered lease in the building and give
--                              them all a price.
--
--   is not distinct from OLD   Only the leases that were following the building.
--                              A lease on its own figure is left alone.
--
--   the property's own units   Scope. Nothing outside the building moves.
--
-- SECURITY INVOKER on purpose. The cascade runs as whoever edited the property,
-- and properties_update is owner_admin only (20260730000200:210-214), so the
-- UPDATE lands as an owner and passes both leases_update and
-- enforce_lease_update_column_scope. Making it SECURITY DEFINER would route the
-- whole statement around RLS to buy nothing.
-- -----------------------------------------------------------------------------
create or replace function public.cascade_property_electricity_rate()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  update public.leases l
  set electricity_rate = new.electricity_rate
  from public.units u
  where u.id = l.unit_id
    and u.property_id = new.id
    and l.status = 'active'
    and l.electricity_rate is not null
    and l.electricity_rate is not distinct from old.electricity_rate;

  return null;
end;
$$;

comment on function public.cascade_property_electricity_rate() is
  'Moves the active leases that were following a building''s electricity rate when that rate changes. Leaves alone any lease on its own figure, any ended lease, and any lease with no meter. Never touches electricity_readings, so a billed month keeps its price.';


-- -----------------------------------------------------------------------------
-- 4. The trigger.
--
-- `of electricity_rate` AND a WHEN clause, both deliberately.
--
-- properties/[id]/edit/page.tsx:185-193 issues an unconditional
-- .update({ name, type, address, type_specific_fields }) on every Save, with no
-- dirty-field check. A plain `after update` trigger would therefore re-stamp
-- every lease in the building each time somebody corrected a typo in the
-- address — clobbering deliberate per-lease rates without the building's rate
-- having moved at all. `of electricity_rate` narrows it to statements that
-- mention the column; the WHEN clause narrows it to the ones that actually
-- change it.
-- -----------------------------------------------------------------------------
drop trigger if exists cascade_property_electricity_rate_trg on public.properties;
create trigger cascade_property_electricity_rate_trg
  after update of electricity_rate on public.properties
  for each row
  when (new.electricity_rate is distinct from old.electricity_rate)
  execute function public.cascade_property_electricity_rate();


-- -----------------------------------------------------------------------------
-- 5. Audit the properties table.
--
-- Without this the ledger is backwards: one cascade writes an audit_log row per
-- lease in the building, each carrying two full lease documents, and NOTHING
-- records who changed the building or what it was before. Asked in six months
-- why forty leases moved at 14:32, the log could answer "they did" but not
-- "because". properties was simply never wired up — audit_write covers leases,
-- payments and expected_payment_history (20260730000400:60-73), electricity
-- readings and charges (20260730000800:194-197, 20260731000400:251-254), and
-- seven more tables (20260804000600), but not master data.
-- -----------------------------------------------------------------------------
drop trigger if exists audit_properties on public.properties;
create trigger audit_properties
  after insert or update or delete on public.properties
  for each row execute function public.audit_write();
