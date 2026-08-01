-- =============================================================================
-- 20260731000200_lease_parties.sql
--
-- Everyone on an agreement who is not the primary tenant: co-lessees, the people
-- actually living or working there, guarantors, co-owners on the landlord side,
-- and whoever to ring when the tenant cannot be reached.
--
-- leases.tenant_id stays exactly as it is, and stays the primary lessee. It is
-- what the balance, the follow-up list, the WhatsApp reminder and every existing
-- policy resolve through, and turning that single link into a many-to-many would
-- have meant rewriting all of them to answer "which of these four people owes the
-- money". One name carries the debt; the rest are on the record.
-- =============================================================================

do $$ begin
  create type lease_party_role as enum
    ('co_lessee', 'occupant', 'guarantor', 'co_owner', 'authorized_contact');
exception when duplicate_object then null; end $$;

create table if not exists public.lease_parties (
  id             uuid primary key default gen_random_uuid(),
  lease_id       uuid not null references public.leases (id) on delete cascade,
  role           lease_party_role not null,
  name           text not null,
  -- Optional: a guarantor on a paper agreement may be a name and nothing more,
  -- and refusing to record them because there is no phone number helps no one.
  phone          text,
  email          text,
  id_proof_type  text,
  id_proof_number text,
  note           text,
  created_by     uuid references public.profiles (id) on delete set null,
  created_at     timestamptz not null default now(),

  constraint lease_parties_name_not_blank check (btrim(name) <> ''),
  -- Same E.164 rule the tenants table uses, so one phone format exists in this
  -- database rather than two. Blank is allowed; malformed is not.
  constraint lease_parties_phone_chk
    check (phone is null or phone ~ '^\+[1-9][0-9]{7,14}$')
);

create index if not exists lease_parties_lease_idx on public.lease_parties (lease_id, role);

comment on table public.lease_parties is
  'Everyone on an agreement besides the primary tenant. The primary tenant remains leases.tenant_id and is the party the balance is owed by.';


-- -----------------------------------------------------------------------------
-- Access: reading and writing a party follows access to its lease, which is the
-- same rule payments and meter readings use. can_access_lease() is safe here —
-- it reads public.leases, a different and already-committed table, so it does
-- not hit the self-reference problem fixed in 20260730000700.
-- -----------------------------------------------------------------------------
alter table public.lease_parties enable row level security;

drop policy if exists lease_parties_select on public.lease_parties;
create policy lease_parties_select on public.lease_parties
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists lease_parties_insert on public.lease_parties;
create policy lease_parties_insert on public.lease_parties
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists lease_parties_update on public.lease_parties;
create policy lease_parties_update on public.lease_parties
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

-- Removing a guarantor changes who can be pursued, so it stays with the owner.
drop policy if exists lease_parties_delete on public.lease_parties;
create policy lease_parties_delete on public.lease_parties
  for delete to authenticated
  using (public.is_owner_admin());

drop trigger if exists audit_lease_parties on public.lease_parties;
create trigger audit_lease_parties
  after insert or update or delete on public.lease_parties
  for each row execute function public.audit_write();

-- The grant block in 20260730000200_rls.sql covers only the tables that existed
-- when it ran. A new table needs its own, or every call fails with "permission
-- denied" no matter what the policies say.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on public.lease_parties from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant select, insert, update, delete on public.lease_parties to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant select, insert, update, delete on public.lease_parties to service_role';
  end if;
end $$;
