-- =============================================================================
-- One statement, two modes.
--
-- 20260803000600 and ...000700 arrived as two separate things: a month's bill
-- for one agreement, and everything pending across a tenant's account. Two
-- functions, two pages, two buttons — and from the office's point of view, two
-- names for one act. You pick a tenant and you produce a statement; the only
-- question is whether it covers a month or the whole account.
--
-- So: one function with an optional month.
--
--   p_month IS NULL  -> everything still pending, oldest first
--   p_month set      -> that month's charges, whether settled or not
--
-- Both cover every agreement the caller can see, which is what makes this an
-- account statement rather than a lease one. A tenant with two shops gets both
-- on the same sheet, and the per-agreement subtotals are what tells them which
-- shop the money is against.
--
-- The shape is identical in both modes so the page renders one thing. What
-- differs is which lines are included and what the bottom line is called — and
-- that second difference is not cosmetic:
--
--   * month mode's total is what the month CHARGED, which for a tenant in
--     arrears is not what they owe. The page says "Total for August".
--   * all-time mode's total IS what they owe. The page says so.
--
-- Calling either one by the other's name would be wrong in a way that only
-- shows up in an argument with a tenant, so the function reports both figures
-- separately and never leaves the screen to work it out.
--
-- get_lease_month_bill() goes, along with the page that called it. Two ways to
-- produce the same document is how they drift apart.
-- =============================================================================

drop function if exists public.get_lease_month_bill(uuid, date);

-- A new signature is a new function, and the old one-argument version would
-- still be callable with one argument too — PostgreSQL refuses to choose
-- between two candidates that differ only in defaults.
drop function if exists public.get_tenant_statement(uuid);

create or replace function public.get_tenant_statement(
  p_tenant_id uuid,
  /** NULL means the whole account. A date means the month containing it. */
  p_month     date default null
)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with bounds as (
    select case when p_month is null then null
                else date_trunc('month', p_month)::date end as month
  ),
  tenant as (
    select t.id, t.name, t.phone from public.tenants t where t.id = p_tenant_id
  ),
  -- RLS decides which agreements are on it. A manager holding one of a tenant's
  -- three units gets a statement for that one.
  scoped_leases as (
    select l.id as lease_id, l.status,
           u.label as unit_label,
           pr.name as property_name, pr.address as property_address
    from public.leases l
    left join public.units u       on u.id = l.unit_id
    left join public.properties pr on pr.id = u.property_id
    where l.tenant_id = p_tenant_id
  ),
  settled as (
    select s.*
    from public.settled_dues_for_leases(array(select lease_id from scoped_leases)) s
  ),
  -- The lines this statement is about, per mode.
  shown as (
    select s.*
    from settled s
    where case
      -- A month bills what it charged, settled or not: a tenant who has paid
      -- needs to see the month they paid for.
      when (select month from bounds) is not null
        then s.period_start = (select month from bounds)
      -- The account lists what is owed. A settled line is not owed, and listing
      -- it buries the four months that are.
      else s.outstanding > 0
    end
  ),
  -- Totals over the WHOLE agreement, not over `shown`: the credit and the
  -- account balance are facts about the agreement whichever mode is on.
  lease_totals as (
    select sl.lease_id,
           coalesce(sum(s.amount), 0)::numeric(14, 2)      as raised,
           coalesce(sum(s.outstanding), 0)::numeric(14, 2) as outstanding,
           min(s.due_date) filter (where s.outstanding > 0) as oldest_unpaid
    from scoped_leases sl
    left join settled s on s.lease_id = sl.lease_id
    group by sl.lease_id
  ),
  shown_totals as (
    select sl.lease_id,
           coalesce(sum(sh.amount), 0)::numeric(14, 2)      as charged,
           coalesce(sum(sh.outstanding), 0)::numeric(14, 2) as still_due,
           min(sh.due_date) as due_date
    from scoped_leases sl
    left join shown sh on sh.lease_id = sl.lease_id
    group by sl.lease_id
  ),
  paid as (
    select sl.lease_id, coalesce(sum(pm.amount), 0)::numeric(14, 2) as amount
    from scoped_leases sl
    left join public.payments pm on pm.lease_id = sl.lease_id
    group by sl.lease_id
  )
  select jsonb_build_object(
    'tenant_id',    t.id,
    'tenant_name',  t.name,
    'tenant_phone', t.phone,
    'as_of',        current_date,
    'month',        (select month from bounds),

    'agreements', coalesce((
      select jsonb_agg(jsonb_build_object(
               'lease_id',         sl.lease_id,
               'unit_label',       sl.unit_label,
               'property_name',    sl.property_name,
               'property_address', sl.property_address,
               'lease_status',     sl.status,
               -- What this statement shows for this agreement.
               'charged',          st.charged,
               'still_due',        st.still_due,
               'due_date',         st.due_date,
               -- What the agreement stands at overall, whichever mode is on.
               'outstanding',      lt.outstanding,
               'oldest_unpaid_due_date', lt.oldest_unpaid,
               'credit',           greatest(p.amount - lt.raised, 0),
               'lines', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'rent_due_id',  sh.rent_due_id,
                          'kind',         sh.kind,
                          'label',        sh.label,
                          'period_start', sh.period_start,
                          'due_date',     sh.due_date,
                          'amount',       sh.amount,
                          'covered',      sh.covered,
                          'outstanding',  sh.outstanding,
                          'opening_reading', er.opening_reading,
                          'closing_reading', er.closing_reading,
                          'units_consumed',  er.units_consumed,
                          'rate_per_unit',   er.rate_per_unit)
                          order by sh.due_date, sh.period_start, sh.kind,
                                   coalesce(sh.label, ''))
                 from shown sh
                 left join public.electricity_readings er
                        on er.lease_id = sh.lease_id
                       and er.period_start = sh.period_start
                       and sh.kind = 'electricity'
                 where sh.lease_id = sl.lease_id
               ), '[]'::jsonb)
             ) order by st.charged desc, lt.outstanding desc, sl.unit_label)
      from scoped_leases sl
      join lease_totals lt on lt.lease_id = sl.lease_id
      join shown_totals st on st.lease_id = sl.lease_id
      join paid p          on p.lease_id  = sl.lease_id
      -- In month mode an agreement with nothing that month is not on the sheet.
      -- In account mode one with nothing owing is not either.
      where case when (select month from bounds) is not null
                 then st.charged > 0
                 else lt.outstanding > 0 end
    ), '[]'::jsonb),

    -- What this statement adds up to, and what the account stands at. In month
    -- mode these differ for anybody in arrears, which is exactly why both are
    -- here rather than one figure the screen has to label carefully.
    'total_charged',     coalesce((select sum(charged) from shown_totals), 0),
    'total_still_due',   coalesce((select sum(still_due) from shown_totals), 0),
    -- Floored per agreement before summing: a credit on one never cancels
    -- arrears on another (ASSUMPTIONS 3.14).
    'total_outstanding', coalesce((select sum(outstanding) from lease_totals), 0),
    'total_credit', coalesce((
      select sum(greatest(p.amount - lt.raised, 0))
      from lease_totals lt join paid p on p.lease_id = lt.lease_id
    ), 0),
    'oldest_unpaid_due_date', (select min(oldest_unpaid) from lease_totals)
  )
  from tenant t;
$$;

comment on function public.get_tenant_statement(uuid, date) is
  'A tenant statement across every agreement the caller can see. With a month it bills that month, settled or not; without one it lists everything still pending. Totals are floored per agreement before summing.';

revoke all on function public.get_tenant_statement(uuid, date) from public;
grant execute on function public.get_tenant_statement(uuid, date) to authenticated, service_role;
