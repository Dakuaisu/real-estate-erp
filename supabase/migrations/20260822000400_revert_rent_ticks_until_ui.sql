-- =============================================================================
-- 20260822000400_revert_rent_ticks_until_ui.sql
--
-- Puts generation and the follow-up list back the way they were, and leaves
-- public.rent_periods in place. Written because 20260822000200 and 000300 were
-- applied to production before the screens that make them usable existed.
--
-- WHAT WAS ACTUALLY WRONG. Two things, neither of them the one that was feared:
--
--   1. rent_generation_health was re-pointed at rent_periods, which is empty.
--      The owner's home screen therefore reports rent as un-raised on every
--      active agreement — a false alarm, and the worst kind, because the banner
--      it fires is the only signal anybody gets when generation genuinely stops.
--
--   2. The nightly job would have raised an UNTICKED August reminder for every
--      lease, and get_follow_up_today counts unticked months as arrears. The
--      next morning the chase list would have shown every tenant in the
--      portfolio, including the ones already reconciled as paid, with no tick
--      control anywhere in the app to clear them.
--
-- What was NOT wrong: the app itself. get_follow_up_today's rent_amount column
-- was declared on FollowUpRow and never read by any screen — the chase and home
-- pages consume the other fourteen columns, all of which survived the change.
--
-- rent_periods is kept. It is additive, nothing reads it, and dropping it would
-- discard a table that is correct and will be needed again the moment the tick
-- UI ships. Its RLS, triggers and grants stay with it.
--
-- REVERSE PATCHES, not restatements. generate_rent_dues has now been rewritten
-- in the catalog seven times; restoring it from any .sql file would revert the
-- p_from anchor, the renewal-gap cursor, its narrowing, and the renewal branch.
-- So each change made by 20260822000200 is undone by swapping its replacement
-- text back, guarded by the same raise-if-absent anchor.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Generation writes rent dues again.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text :=
       E'      insert into public.rent_periods (lease_id, period_start, period_end, due_date)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due)\n'
    || E'      on conflict (lease_id, period_start) do nothing;';
  v_to   constant text :=
       E'      insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount, kind)\n'
    || E'      values (r.id, v_period_start, v_period_end, v_due, r.rent_amount, \'rent\')\n'
    || E'      on conflict (lease_id, period_start) where kind = \'rent\' do nothing;';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception
      'generate_rent_dues: the reminder insert was not found — it may already have been reverted. Check with pg_get_functiondef before re-running.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$gen$;


-- -----------------------------------------------------------------------------
-- 2. The cursor selects the rent amount again.
--
-- Must run AFTER step 1: the insert restored above names r.rent_amount, and the
-- cursor has to be supplying it. Doing these the other way round would leave a
-- moment where the function references a column its own cursor does not select —
-- which plpgsql would not complain about until the job ran, at 01:00.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old  text;
  v_new  text;
  v_from constant text := E'    select l.id, l.due_day, l.start_date, l.end_date,';
  v_to   constant text := E'    select l.id, l.rent_amount, l.due_day, l.start_date, l.end_date,';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position(v_from in v_old) = 0 then
    raise exception
      'generate_rent_dues: the trimmed cursor was not found — it may already have been reverted.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$gen$;

comment on function public.generate_rent_dues(date, int, date) is
  'Nightly job (Spec Section 6). Raises rent and active recurring charges for every month in the look-back window whose due date has passed and which is not already billed, so a missed night heals itself. Idempotent via rent_dues_rent_uk.';


-- -----------------------------------------------------------------------------
-- 3. The generation banner looks at rent dues again, and stops crying wolf.
-- -----------------------------------------------------------------------------
do $health$
declare
  v_old  text;
  v_new  text;
  v_from constant text :=
       E'      select 1 from public.rent_periods rp\n'
    || E'      where rp.lease_id = l.id\n'
    || E'        and rp.period_start = m.period_start';
  v_to   constant text :=
       E'      select 1 from public.rent_dues rd\n'
    || E'      where rd.lease_id = l.id\n'
    || E'        and rd.period_start = m.period_start\n'
    || E'        and rd.kind = \'rent\'';
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position(v_from in v_old) = 0 then
    raise exception
      'rent_generation_health: the reminder probe was not found — it may already have been reverted.';
  end if;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;
end
$health$;


-- -----------------------------------------------------------------------------
-- 4. The follow-up list, exactly as 20260801000200 left it.
--
-- Safe to restate: this function has never been catalog-patched. This is that
-- definition verbatim, so the chase screen goes back to counting rent in rupees
-- along with everything else.
-- -----------------------------------------------------------------------------
drop function if exists public.get_follow_up_today(date);

create or replace function public.get_follow_up_today(p_as_of date default (now() at time zone 'Asia/Kolkata')::date)
returns table (
  lease_id               uuid,
  tenant_id              uuid,
  tenant_name            text,
  tenant_phone           text,
  property_id            uuid,
  property_name          text,
  unit_label             text,
  rent_amount            numeric,
  total_outstanding      numeric,
  expected_payment_date  date,
  oldest_unpaid_due_date date,
  urgency_date           date,
  days_late              integer,
  lease_status           lease_status,
  reason                 text
)
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with scoped as (
    select l.id            as lease_id,
           l.tenant_id     as tenant_id,
           l.rent_amount   as rent_amount,
           l.expected_payment_date as expected_payment_date,
           l.status        as lease_status,
           u.property_id   as property_id,
           u.label         as unit_label,
           pr.name         as property_name,
           t.name          as tenant_name,
           t.phone         as tenant_phone
    from public.leases l
    join public.units u       on u.id = l.unit_id
    join public.properties pr on pr.id = u.property_id
    join public.tenants t     on t.id = l.tenant_id
  ),
  due_by_lease as (
    select rd.lease_id, sum(rd.amount) as total_due
    from public.rent_dues rd
    group by rd.lease_id
  ),
  paid_by_lease as (
    select pm.lease_id, sum(pm.amount) as total_paid
    from public.payments pm
    group by pm.lease_id
  ),
  totals as (
    select s.lease_id,
           coalesce(d.total_due, 0)  as total_due,
           coalesce(p.total_paid, 0) as total_paid
    from scoped s
    left join due_by_lease  d on d.lease_id = s.lease_id
    left join paid_by_lease p on p.lease_id = s.lease_id
  ),
  owing as (
    select lease_id, total_paid
    from totals
    where total_due - total_paid > 0
  ),
  cumulative as (
    select rd.lease_id,
           rd.due_date,
           sum(rd.amount) over (
             partition by rd.lease_id
             order by rd.due_date, rd.period_start, rd.kind, coalesce(rd.label, ''), rd.id
             rows between unbounded preceding and current row
           ) as cum_amount
    from public.rent_dues rd
    where rd.lease_id in (select lease_id from owing)
  ),
  first_uncovered as (
    select c.lease_id,
           min(c.due_date) as oldest_unpaid_due_date
    from cumulative c
    join owing o on o.lease_id = c.lease_id
    where c.cum_amount > o.total_paid
    group by c.lease_id
  )
  select s.lease_id,
         s.tenant_id,
         s.tenant_name,
         s.tenant_phone,
         s.property_id,
         s.property_name,
         s.unit_label,
         s.rent_amount,
         greatest(tt.total_due - tt.total_paid, 0)::numeric(14, 2),
         s.expected_payment_date,
         fu.oldest_unpaid_due_date,
         coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date),
         (p_as_of - coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date))::int,
         s.lease_status,
         case
           when s.expected_payment_date is not null
                and s.expected_payment_date < p_as_of then 'expected_date_missed'
           when s.expected_payment_date is not null   then 'expected_date_today'
           else 'overdue_no_expected_date'
         end
  from scoped s
  join totals tt         on tt.lease_id = s.lease_id
  left join first_uncovered fu on fu.lease_id = s.lease_id
  where greatest(tt.total_due - tt.total_paid, 0) > 0
    and (
      (s.expected_payment_date is not null and s.expected_payment_date <= p_as_of)
      or (s.expected_payment_date is null
          and fu.oldest_unpaid_due_date is not null
          and fu.oldest_unpaid_due_date < p_as_of)
    )
  order by coalesce(s.expected_payment_date, fu.oldest_unpaid_due_date) asc,
           greatest(tt.total_due - tt.total_paid, 0) desc,
           s.tenant_name asc;
$$;

comment on function public.get_follow_up_today(date) is
  'Who to chase today (Spec Section 7). A lease appears when it owes money and its chase date has arrived.';

revoke all on function public.get_follow_up_today(date) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function public.get_follow_up_today(date) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.get_follow_up_today(date) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.get_follow_up_today(date) to service_role';
  end if;
end $$;


-- -----------------------------------------------------------------------------
-- 5. Clear any reminders already raised.
--
-- Empty on a same-day revert, and not empty if the nightly job has run since.
-- An unticked August reminder left behind would put every tenant back on the
-- chase list the moment the tick work is resumed and 000300 re-applied.
-- -----------------------------------------------------------------------------
delete from public.rent_periods;
