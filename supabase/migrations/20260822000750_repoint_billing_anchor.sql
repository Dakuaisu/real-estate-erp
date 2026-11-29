-- =============================================================================
-- 20260822000750_repoint_billing_anchor.sql
--
-- Two defects found by the pre-ship audit, both of which had to be fixed BEFORE
-- 20260822000800 runs. Hence 000750: it sorts between the last safe migration
-- and the destructive one.
--
-- 1. THE BILLING ANCHOR GOES BLIND WHEN THE RENT DUES ARE DELETED.
--
-- generate_rent_dues decides the earliest month it may raise from
-- lease_billing_anchor(), which reads:
--
--     (select min(rd.period_start) from public.rent_dues rd
--       where rd.lease_id = p_lease_id and rd.kind = 'rent')
--
-- and from lease_predecessor_floor(), which reads the same table the same way
-- (20260808000600:295-317, :333-349). 20260822000800 deletes every one of those
-- rows. From that moment both subqueries return NULL for every lease, for ever,
-- and nothing else in the change re-points them.
--
-- What that costs, concretely. The anchor collapses to
-- date_trunc('month', l.start_date) — the real tenancy start, which for this
-- portfolio is 2026-08-01 but for any backdated lease is years ago. The catch-up
-- window is three months (20260808000100:189) and the cron body passes only the
-- date (20260730000500:57), so the loop walks four months and raises a reminder
-- for each. get_follow_up_today counts every unticked month whose due date has
-- passed, so the morning after the first nightly run the chase list shows the
-- whole portfolio months behind — including every tenant already reconciled.
-- That is precisely the failure 20260822000400 was written to prevent, arriving
-- from the other direction.
--
-- It also regresses the renewal-gap fix: with lease_predecessor_floor NULL, a
-- successor agreement is raised a month its predecessor already billed, so one
-- unit shows the same month owed on two leases.
--
-- ASSUMPTIONS.md:1084-1092 states the invariant being protected here: catch-up
-- must heal a gap without inventing history.
--
-- 2. THE IST CALENDAR-DAY FIX WAS SILENTLY REVERTED.
--
-- 20260808000600:363-390 swept every function using current_date onto
-- (now() at time zone 'Asia/Kolkata')::date, argument defaults included. That
-- sweep reached get_follow_up_today's `p_as_of date default current_date`.
--
-- 20260822000300, 000400 and 000500 each restated that function from its source
-- file, and the source file still says current_date — so each one quietly put
-- the UTC calendar day back. Between 00:00 and 05:30 IST the follow-up list
-- computes against yesterday, which is exactly when the nightly jobs run. The
-- .sql files are corrected; this fixes the function already deployed.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Both helpers read the reminders instead of the dues.
--
-- `create or replace`, not a patch: neither function has ever been rewritten in
-- the catalog, so restating them cannot revert anything. Their shape is
-- unchanged — only the table they look in.
--
-- Kept SECURITY DEFINER / STABLE / search_path exactly as 20260808000600 left
-- them, because generate_rent_dues calls them from a cursor that runs as the
-- job's role.
-- -----------------------------------------------------------------------------
create or replace function public.lease_predecessor_floor(p_lease_id uuid)
returns date
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select (max(rp.period_start) + interval '1 month')::date
    from public.rent_periods rp
   where rp.lease_id = (
     select l.renewed_from_lease_id from public.leases l where l.id = p_lease_id
   );
$$;

comment on function public.lease_predecessor_floor(uuid) is
  'The month after the last one its predecessor was raised, or NULL when the lease is not a renewal. Reads rent_periods since 20260822000750 — the rent dues it used to read no longer exist.';

create or replace function public.lease_billing_anchor(
  p_lease_id     uuid,
  p_start_date   date,
  p_renewed_from uuid
)
returns date
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select greatest(
           coalesce(
             (select min(rp.period_start) from public.rent_periods rp
               where rp.lease_id = p_lease_id),
             date_trunc('month', p_start_date)::date
           ),
           public.lease_predecessor_floor(p_lease_id)
         );
$$;

comment on function public.lease_billing_anchor(uuid, date, uuid) is
  'The earliest month generation may raise for this agreement: the first month already raised, else the month it began, never behind its predecessor. Reads rent_periods since 20260822000750.';


-- -----------------------------------------------------------------------------
-- 2. The follow-up list back on the Indian calendar day.
--
-- Patched rather than restated: the deployed definition is the one 000500
-- installed, and swapping the default in place cannot disturb the body.
-- -----------------------------------------------------------------------------
do $ist$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_follow_up_today';

  if position('DEFAULT CURRENT_DATE' in upper(v_old)) = 0 then
    raise notice 'get_follow_up_today already uses the IST calendar day; nothing to do';
  else
    v_new := regexp_replace(
      v_old,
      'DEFAULT CURRENT_DATE',
      'DEFAULT (now() at time zone ''Asia/Kolkata'')::date',
      'i');
    execute v_new;
    raise notice 'get_follow_up_today moved back onto the Asia/Kolkata calendar day';
  end if;
end
$ist$;


-- -----------------------------------------------------------------------------
-- 3. Prove it, rather than trusting it.
--
-- If either helper still names rent_dues after this, 20260822000800 is about to
-- delete the ground under it and the first nightly run invents months for the
-- whole portfolio. Better to stop here.
-- -----------------------------------------------------------------------------
do $verify$
declare
  v_bad text[];
begin
  select array_agg(p.proname order by p.proname) into v_bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('lease_billing_anchor', 'lease_predecessor_floor')
     and pg_get_functiondef(p.oid) like '%rent_dues%';

  if v_bad is not null then
    raise exception
      'still reading rent_dues after the repoint: %. 20260822000800 must not run.',
      array_to_string(v_bad, ', ');
  end if;
end
$verify$;


-- -----------------------------------------------------------------------------
-- 4. The tick trigger, corrected. Two defects, both found by the audit.
--
-- (a) UNDO WAS IMPOSSIBLE. Un-ticking sends settled_at = NULL and leaves
--     settled_by set, which violates rent_periods_settled_chk
--     ("settled_by is null or settled_at is not null"). Every attempt failed
--     with a check violation the user could do nothing about. Fixed in the
--     database rather than the client, so no caller can get it wrong: clearing
--     the tick clears who made it.
--
-- (b) EDITING A NOTE RE-ASSIGNED THE TICK. The old body stamped
--     settled_by := auth.uid() on any update where settled_at was non-null —
--     including a note-only edit. A manager adding "paid 30,000 in cash" to a
--     month the owner had ticked silently became the person who said the money
--     arrived. For a column whose entire purpose is attribution, that is the one
--     thing it must not do. Now only the transition into settled stamps it.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_rent_period_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role  app_role := public.current_app_role();
  v_actor uuid      := auth.uid();
  v_newly_settled boolean := new.settled_at is not null
                             and (tg_op = 'INSERT' or old.settled_at is null);
begin
  -- Clearing the tick clears its author, whatever the caller sent. Keeps
  -- rent_periods_settled_chk satisfiable from any client.
  if new.settled_at is null then
    new.settled_by := null;
  end if;

  -- pg_cron, the migration runner, generation. No request role, no JWT.
  if public.request_role_name() is null then
    return new;
  end if;

  if v_role = 'owner_admin' then
    if v_newly_settled and new.settled_by is null then
      new.settled_by := v_actor;
    end if;
    return new;
  end if;

  if v_role <> 'property_manager' then
    raise exception 'Not authorized to change a rent reminder' using errcode = '42501';
  end if;

  if tg_op = 'INSERT' then
    raise exception
      'Rent reminders are raised by the system, not by hand. Ask the owner to add an earlier month'
      using errcode = '42501';
  end if;

  if new.id           is distinct from old.id
     or new.lease_id     is distinct from old.lease_id
     or new.period_start is distinct from old.period_start
     or new.period_end   is distinct from old.period_end
     or new.due_date     is distinct from old.due_date
     or new.created_at   is distinct from old.created_at
  then
    raise exception
      'A rent reminder belongs to one agreement and one month, and neither can be edited'
      using errcode = '42501';
  end if;

  -- Un-ticking is the owner's call: it removes a record of somebody having said
  -- the money arrived.
  if old.settled_at is not null and new.settled_at is null then
    raise exception 'Only the owner can undo a rent tick' using errcode = '42501';
  end if;

  -- Only the act of ticking files it under you. Editing the note does not.
  if v_newly_settled then
    new.settled_by := v_actor;
  end if;

  return new;
end;
$$;

comment on function public.enforce_rent_period_scope() is
  'Column scope for rent_periods. A manager may tick a month and leave a note; they may not move a reminder to another lease or month, and they may not un-tick. settled_by is stamped only by the act of ticking — editing a note never re-assigns it — and is cleared whenever the tick is.';


-- -----------------------------------------------------------------------------
-- 5. The tenant screen learns which rent months are outstanding.
--
-- Its WhatsApp link builds a reminder from totalOutstanding alone, and that
-- figure is electricity and charges only. A tenant three months behind on rent
-- with a settled meter would be sent "the amount currently due is Rs 0.00" —
-- or, once buildReminderMessage refuses to quote a zero, a reminder with no
-- amount and no months in it at all.
--
-- Adding the months to the payload is what lets that screen say the same true
-- thing the chase list says. Patched, not restated: get_tenant_page has been
-- rewritten in the catalog by 20260822000600 and its source file no longer
-- matches what is deployed.
-- -----------------------------------------------------------------------------
do $tp$
declare
  v_old  text;
  v_new  text;
  v_from constant text := E'               \'id\', tl.id,\n';
  v_to   constant text :=
       E'               \'id\', tl.id,\n'
    || E'               \'unpaid_rent_months\', coalesce((\n'
    || E'                 select jsonb_agg(rp.period_start order by rp.period_start)\n'
    || E'                 from public.rent_periods rp\n'
    || E'                 where rp.lease_id = tl.id\n'
    || E'                   and rp.settled_at is null\n'
    || E'                   and rp.due_date <= (now() at time zone ''Asia/Kolkata'')::date\n'
    || E'               ), ''[]''::jsonb),\n';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_tenant_page';

  if position(v_from in v_old) = 0 then
    raise exception
      'get_tenant_page: the lease jsonb anchor was not found — refusing to guess.';
  end if;

  if position('unpaid_rent_months' in v_old) > 0 then
    raise notice 'get_tenant_page already reports unpaid rent months; nothing to do';
  else
    v_new := replace(v_old, v_from, v_to);
    execute v_new;
  end if;
end
$tp$;
