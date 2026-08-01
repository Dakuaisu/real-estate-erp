-- =============================================================================
-- 20260731000500_lifecycle_views.sql
--   * get_unit_directory()  — unit status, with occupancy derived not stored
--   * get_expiring_soon()   — the live "coming up" list
--   * renew_lease()         — renewal as one transaction
-- =============================================================================


-- -----------------------------------------------------------------------------
-- get_unit_directory(property_id) — one row per unit, with its real status.
--
-- The status a user sees combines two different kinds of fact, and only one of
-- them is stored:
--
--   under_maintenance / blocked / reserved / unavailable
--       decisions someone made. Stored on units.availability, because nothing
--       else in the database implies them.
--
--   vacant / occupied / notice_period
--       consequences of the leases on the unit. DERIVED here, every time.
--
-- Storing occupancy would create a second source of truth for something the
-- leases already answer, and the two would drift the first time somebody ended a
-- lease without remembering to change the unit — leaving a flat that reads
-- "occupied" with nobody in it. A deliberate state beats a derived one when both
-- apply, so a unit under maintenance says so even while a tenant is still in it.
-- -----------------------------------------------------------------------------
create or replace function public.get_unit_directory(p_property_id uuid default null)
returns table (
  unit_id           uuid,
  unit_label        text,
  property_id       uuid,
  property_name     text,
  availability      unit_availability,
  availability_note text,
  status            text,
  lease_id          uuid,
  tenant_id         uuid,
  tenant_name       text,
  rent_amount       numeric,
  lease_start_date  date,
  lease_end_date    date,
  notice_given_on   date,
  total_outstanding numeric
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with current_lease as (
    -- The lease that represents the unit right now: an active one if there is
    -- one, otherwise the most recent, so an empty flat still shows who left.
    select distinct on (l.unit_id)
           l.unit_id, l.id as lease_id, l.tenant_id, l.rent_amount,
           l.start_date, l.end_date, l.notice_given_on, l.status
    from public.leases l
    order by l.unit_id,
             (l.status = 'active') desc,
             l.start_date desc nulls last,
             l.created_at desc
  )
  select u.id,
         u.label,
         u.property_id,
         pr.name,
         u.availability,
         u.availability_note,
         case
           when u.availability <> 'available' then u.availability::text
           when cl.status = 'active' and cl.notice_given_on is not null then 'notice_period'
           when cl.status = 'active' then 'occupied'
           else 'vacant'
         end,
         case when cl.status = 'active' then cl.lease_id else null end,
         case when cl.status = 'active' then cl.tenant_id else null end,
         case when cl.status = 'active' then t.name else null end,
         case when cl.status = 'active' then cl.rent_amount else null end,
         case when cl.status = 'active' then cl.start_date else null end,
         case when cl.status = 'active' then cl.end_date else null end,
         case when cl.status = 'active' then cl.notice_given_on else null end,
         coalesce((
           select greatest(
                    coalesce((select sum(rd.amount) from public.rent_dues rd
                               where rd.lease_id = cl.lease_id), 0)
                    - coalesce((select sum(pm.amount) from public.payments pm
                                 where pm.lease_id = cl.lease_id), 0),
                    0)
           where cl.status = 'active'
         ), 0)::numeric(14, 2)
  from public.units u
  join public.properties pr on pr.id = u.property_id
  left join current_lease cl on cl.unit_id = u.id
  left join public.tenants t on t.id = cl.tenant_id
  where p_property_id is null or u.property_id = p_property_id
  order by pr.name, u.label;
$$;

comment on function public.get_unit_directory(uuid) is
  'Units with a combined status. Maintenance/blocked/reserved/unavailable are stored on the unit; vacant/occupied/notice period are derived from its leases so the two cannot contradict each other.';


-- -----------------------------------------------------------------------------
-- get_expiring_soon(within_days) — what needs attention before it lapses.
--
-- Computed live on every call, exactly like the follow-up list, and for the same
-- reason: nothing here should depend on a background job having run. Section 11
-- rules out reminder cycles and notifications, and this is not one — it is a
-- query the screen runs, not a message anybody is sent.
--
-- There is no lower bound on the date. Something that expired three weeks ago is
-- more urgent than something expiring next month, not less, so it stays on the
-- list with a negative days_remaining until it is dealt with.
-- -----------------------------------------------------------------------------
create or replace function public.get_expiring_soon(
  p_within_days int  default 60,
  p_as_of       date default current_date
)
returns table (
  kind           text,
  entity_id      uuid,
  lease_id       uuid,
  title          text,
  detail         text,
  due_on         date,
  days_remaining int,
  property_id    uuid,
  property_name  text,
  unit_label     text,
  tenant_name    text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with active_leases as (
    select l.*, u.property_id, u.label as unit_label, pr.name as property_name, t.name as tenant_name
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    join public.tenants t     on t.id = l.tenant_id
    where l.status = 'active'
  )
  select 'lease_expiry', al.id, al.id,
         'Agreement expires',
         al.tenant_name || ' · ' || al.unit_label,
         al.end_date,
         (al.end_date - p_as_of)::int,
         al.property_id, al.property_name, al.unit_label, al.tenant_name
  from active_leases al
  where al.end_date is not null
    and al.end_date <= p_as_of + p_within_days
    and al.renewal_status not in ('renewed', 'terminated')

  union all

  select 'lock_in_end', al.id, al.id,
         'Lock-in ends',
         al.tenant_name || ' · ' || al.unit_label,
         (al.start_date + (al.lock_in_months || ' months')::interval)::date,
         ((al.start_date + (al.lock_in_months || ' months')::interval)::date - p_as_of)::int,
         al.property_id, al.property_name, al.unit_label, al.tenant_name
  from active_leases al
  where al.start_date is not null
    and al.lock_in_months is not null
    and al.lock_in_months > 0
    and (al.start_date + (al.lock_in_months || ' months')::interval)::date
        <= p_as_of + p_within_days

  union all

  -- Notice has been served: the date the unit actually comes free.
  select 'notice_ending', al.id, al.id,
         'Notice period ends',
         al.tenant_name || ' · ' || al.unit_label,
         (al.notice_given_on + coalesce(al.notice_period_days, 0))::date,
         ((al.notice_given_on + coalesce(al.notice_period_days, 0))::date - p_as_of)::int,
         al.property_id, al.property_name, al.unit_label, al.tenant_name
  from active_leases al
  where al.notice_given_on is not null
    and (al.notice_given_on + coalesce(al.notice_period_days, 0))::date
        <= p_as_of + p_within_days

  union all

  -- Registration outstanding. Dated from the start of the tenancy, because an
  -- unregistered agreement is already late the day the tenant moves in.
  select 'registration_pending', al.id, al.id,
         'Agreement not registered',
         al.tenant_name || ' · ' || al.unit_label,
         al.start_date,
         (coalesce(al.start_date, p_as_of) - p_as_of)::int,
         al.property_id, al.property_name, al.unit_label, al.tenant_name
  from active_leases al
  where al.registration_status = 'pending'

  union all

  select 'document_expiry', d.id, null::uuid,
         'Document expires',
         d.file_name,
         d.expires_on,
         (d.expires_on - p_as_of)::int,
         case when d.entity_type = 'property' then d.entity_id else null end,
         null::text, null::text, null::text
  from public.documents d
  where d.expires_on is not null
    and d.expires_on <= p_as_of + p_within_days

  order by 6 asc nulls last;
$$;

comment on function public.get_expiring_soon(int, date) is
  'Live list of agreements expiring, lock-ins and notice periods ending, registrations outstanding and documents expiring. Computed on every call; depends on no scheduled job.';


-- -----------------------------------------------------------------------------
-- renew_lease() — create the replacement agreement in one transaction.
--
-- It is a function rather than a sequence of calls from the browser for the
-- reason set out in ASSUMPTIONS 5.11: the app previously did a multi-step write
-- as separate API calls, and a failure between them left the data half-changed
-- and silently wrong. A renewal is three writes — create the new agreement, copy
-- its terms across, close the old one — and a half-done renewal is a unit with
-- two live agreements or none.
--
-- SECURITY INVOKER, so the leases_insert policy decides who may do this: the
-- owner, or the manager assigned to that property. The is_owner_admin-style
-- check other functions carry is not needed here; the policies are the control
-- and they apply to every statement below.
--
-- What deliberately does NOT move: rent periods, payments, meter readings and
-- deposit entries all stay on the old agreement. That is the whole point of
-- renewing into a new row — each agreement keeps the history that happened under
-- it, and outstanding arrears remain visible against the tenancy that incurred
-- them rather than appearing as debt under an agreement that had not started.
-- -----------------------------------------------------------------------------
create or replace function public.renew_lease(
  p_lease_id     uuid,
  p_start_date   date,
  p_end_date     date    default null,
  p_rent_amount  numeric default null,
  p_due_day      int     default null,
  p_copy_charges boolean default true,
  p_copy_parties boolean default true
)
returns uuid
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  old_lease public.leases%rowtype;
  v_new_id  uuid;
  v_month   date := date_trunc('month', p_start_date)::date;
begin
  -- RLS-filtered: invisible lease behaves exactly like a missing one.
  select * into old_lease from public.leases where id = p_lease_id;
  if not found then
    raise exception 'That agreement does not exist, or is not one of yours'
      using errcode = '42501';
  end if;

  if old_lease.renewal_status = 'renewed' then
    raise exception 'This agreement has already been renewed'
      using errcode = '23505';
  end if;

  insert into public.leases (
    unit_id, tenant_id, rent_amount, due_day, escalation_terms, deposit,
    electricity_rate, status, start_date, end_date, possession_date, handover_date,
    notice_period_days, lock_in_months, registration_status, stamp_duty_paid_by,
    utilities_paid_by, parking_slots, renewed_from_lease_id, renewal_status
  )
  values (
    old_lease.unit_id, old_lease.tenant_id,
    coalesce(p_rent_amount, old_lease.rent_amount),
    coalesce(p_due_day, old_lease.due_day),
    old_lease.escalation_terms, old_lease.deposit,
    old_lease.electricity_rate, 'active', p_start_date, p_end_date,
    old_lease.possession_date, old_lease.handover_date,
    old_lease.notice_period_days, old_lease.lock_in_months,
    -- A renewal is a fresh agreement, so its registration starts over rather
    -- than inheriting the old one's number and date.
    case when old_lease.registration_status = 'not_required'
         then 'not_required'::registration_status
         else 'pending'::registration_status end,
    old_lease.stamp_duty_paid_by, old_lease.utilities_paid_by,
    old_lease.parking_slots, old_lease.id, 'not_started'
  )
  returning id into v_new_id;

  if p_copy_charges then
    insert into public.lease_charges
      (lease_id, name, category, amount, start_month, end_month, active, note, created_by)
    select v_new_id, lc.name, lc.category, lc.amount, v_month, null, true, lc.note, auth.uid()
    from public.lease_charges lc
    where lc.lease_id = old_lease.id and lc.active;
  end if;

  if p_copy_parties then
    insert into public.lease_parties
      (lease_id, role, name, phone, email, id_proof_type, id_proof_number, note, created_by)
    select v_new_id, lp.role, lp.name, lp.phone, lp.email,
           lp.id_proof_type, lp.id_proof_number, lp.note, auth.uid()
    from public.lease_parties lp
    where lp.lease_id = old_lease.id;
  end if;

  update public.leases
     set status         = 'ended',
         renewal_status = 'renewed',
         renewal_date   = p_start_date,
         -- The old agreement stops generating rent the day the new one starts.
         end_date       = coalesce(end_date, p_start_date - 1)
   where id = old_lease.id;

  return v_new_id;
end;
$$;

comment on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) is
  'Creates the replacement agreement, optionally copying charges and parties, and closes the old one — in one transaction. Rent periods, payments and deposits stay with the agreement they arose under.';

revoke all on function public.get_unit_directory(uuid) from public;
revoke all on function public.get_expiring_soon(int, date) from public;
revoke all on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_unit_directory(uuid) from anon';
    execute 'revoke all on function public.get_expiring_soon(int, date) from anon';
    execute 'revoke all on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_unit_directory(uuid) to authenticated';
    execute 'grant execute on function public.get_expiring_soon(int, date) to authenticated';
    execute 'grant execute on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_unit_directory(uuid) to service_role';
    execute 'grant execute on function public.get_expiring_soon(int, date) to service_role';
    execute 'grant execute on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) to service_role';
  end if;
end $$;
