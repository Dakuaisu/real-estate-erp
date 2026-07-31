-- =============================================================================
-- 20260730000600_integrity.sql
--
-- Two things the earlier migrations left to the UI, which is not good enough when
-- the tables are reachable directly over the Supabase API:
--
--   1. an atomic replacement for a property manager's assignments, so a failed
--      insert cannot leave them with no access at all
--   2. constraints the forms already enforce but the database did not
--
-- Written as a separate migration so it applies cleanly with `supabase db push`
-- to a project that already has the earlier ones.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- set_property_assignments(user, properties)
--
-- The Staff screen used to DELETE every assignment and then INSERT the new set as
-- two separate API calls. If the insert failed — a dropped connection, a policy
-- change, a bad property id — the delete had already committed and the manager
-- was left seeing nothing at all, silently, until somebody noticed.
--
-- A function body is one transaction, so now it either fully applies or does
-- nothing.
--
-- SECURITY INVOKER on purpose: the property_assignments policies still decide
-- whether this caller may write, exactly as they did for the two separate
-- statements. The is_owner_admin() check below adds nothing to that — it exists so
-- the caller gets a clear message instead of a bare RLS violation, or worse, a
-- silent no-op when the replacement set happens to be empty.
-- -----------------------------------------------------------------------------
create or replace function public.set_property_assignments(
  p_user_id      uuid,
  p_property_ids uuid[]
)
returns integer
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_count int;
begin
  if not public.is_owner_admin() then
    raise exception 'Only the owner can change property assignments'
      using errcode = '42501';
  end if;

  if not exists (select 1 from public.profiles p where p.id = p_user_id) then
    raise exception 'No such staff member' using errcode = '23503';
  end if;

  delete from public.property_assignments where user_id = p_user_id;

  if p_property_ids is not null and array_length(p_property_ids, 1) > 0 then
    insert into public.property_assignments (user_id, property_id)
    select p_user_id, ids.property_id
    from unnest(p_property_ids) as ids(property_id)
    on conflict (user_id, property_id) do nothing;
  end if;

  select count(*) into v_count
  from public.property_assignments pa
  where pa.user_id = p_user_id;

  return v_count;
end;
$$;

comment on function public.set_property_assignments(uuid, uuid[]) is
  'Replaces a property manager''s assignments in a single transaction. Authorization is the property_assignments RLS policies.';

revoke all on function public.set_property_assignments(uuid, uuid[]) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.set_property_assignments(uuid, uuid[]) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.set_property_assignments(uuid, uuid[]) to authenticated';
  end if;
  -- Not granted to service_role: the local seed script writes the rows directly,
  -- and the secret key has no owner_admin identity for the check above.
end $$;


-- -----------------------------------------------------------------------------
-- Constraints the forms enforced but the database did not.
--
-- The browser is not the only way in. Any authenticated user can call the tables
-- directly with the publishable key, and RLS decides *whose* rows they may touch,
-- not whether the values make sense. A blank property name or an empty payment
-- mode would be accepted and would then render as an empty row nobody can
-- identify.
--
-- Guarded by name so re-running the migration is safe.
-- -----------------------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select *
    from (values
      ('properties', 'properties_name_not_blank',       'length(btrim(name)) > 0'),
      ('units',      'units_label_not_blank',           'length(btrim(label)) > 0'),
      ('tenants',    'tenants_name_not_blank',          'length(btrim(name)) > 0'),
      ('profiles',   'profiles_name_not_blank',         'length(btrim(name)) > 0'),
      ('payments',   'payments_mode_not_blank',         'length(btrim(mode)) > 0'),
      ('documents',  'documents_file_name_not_blank',   'length(btrim(file_name)) > 0'),
      ('documents',  'documents_drive_file_id_not_blank', 'length(btrim(drive_file_id)) > 0')
    ) as t(table_name, constraint_name, expression)
  loop
    if not exists (
      select 1 from pg_constraint c
      join pg_class rel on rel.oid = c.conrelid
      join pg_namespace n on n.oid = rel.relnamespace
      where n.nspname = 'public'
        and rel.relname = r.table_name
        and c.conname = r.constraint_name
    ) then
      execute format('alter table public.%I add constraint %I check (%s)',
                     r.table_name, r.constraint_name, r.expression);
    end if;
  end loop;
end $$;


-- A payment dated in the future would count money that has not arrived towards a
-- tenant's balance and drop them off the follow-up list early. The form already
-- caps the date picker at today; this makes it true of the table as well.
--
-- current_date in a CHECK is mutable, which is normally a dump/restore hazard —
-- but only in the direction that becomes *less* true over time. A row that
-- satisfied `paid_date <= current_date` when written still satisfies it on every
-- later restore, so this particular comparison is safe.
do $$
begin
  if not exists (
    select 1 from pg_constraint where conname = 'payments_paid_date_not_future'
  ) then
    alter table public.payments
      add constraint payments_paid_date_not_future check (paid_date <= current_date);
  end if;
end $$;


-- Note on what is deliberately NOT constrained:
--
--   leases.rent_amount stays `>= 0` rather than `> 0`. A zero-rent lease is a real
--   arrangement — a rent-free fit-out period, or a caretaker in a unit — and it
--   behaves correctly throughout: zero-amount rent periods are generated, and the
--   FIFO walk marks them paid (covered by the randomised cross-check in
--   01_fifo_allocation_test.sql). Blocking it would remove a legitimate case to
--   guard against a typo the form already catches.
