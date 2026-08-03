-- =============================================================================
-- 20260805000100_no_lock_in_reminder.sql
--
-- "Lock-in ends" comes off the Coming up list.
--
-- Every other line on that screen is something somebody has to DO before a date
-- passes: renew the agreement, register it, hand the unit back, replace an
-- expiring document. A lock-in ending is not an action — it is a term of the
-- agreement quietly ceasing to bind, and nobody has to do anything about it on
-- the day. Listing it alongside the rest taught people that some items on the
-- screen can be ignored, which is the worst thing a list like this can teach.
--
-- The lock-in itself is untouched. leases.lock_in_months still exists, is still
-- editable, and the lease page still shows "Lock-in · 11 months · to 15 Jan
-- 2027" — the fact is still on file where somebody looking at the agreement can
-- see it. What goes away is being reminded of it.
--
-- Everything else about this function is unchanged. The definition below is the
-- one from 20260731000500 with that one branch removed, so nothing else can
-- drift. Same signature, so the grants stand as they are.
-- =============================================================================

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
  'Live list of agreements expiring, notice periods ending, registrations outstanding and documents expiring. Computed on every call; depends on no scheduled job. A lock-in ending is deliberately NOT listed — it needs no action on the day.';
