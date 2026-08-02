-- =============================================================================
-- A tenant's whole account: everything still owed, and what each piece is for.
--
-- The companion to get_lease_month_bill(). That one answers "what is this
-- month's bill"; this one answers "what do I owe you, and why" — every unpaid
-- line across every agreement the tenant holds, oldest first, grouped by unit.
--
-- A read, like the other two. Nothing is stored, nothing is numbered, and it is
-- not an invoice (Section 11).
--
-- ---------------------------------------------------------------------------
-- The rule that makes this arithmetic non-obvious
-- ---------------------------------------------------------------------------
-- Allocation is per lease (ASSUMPTIONS 1.2) and the total is floored per lease
-- (3.14). A tenant ₹5,000 in credit on one flat and ₹5,000 behind on another owes
-- ₹5,000 and must not read as settled — so the floor is applied to each
-- agreement BEFORE summing, never to the sum. Summing raw balances would net the
-- credit against the arrears, which is both wrong and wrong in the direction
-- nobody notices, because it reads as good news.
--
-- Credits are therefore reported per agreement alongside the arrears rather than
-- deducted from them. The tenant can see both; the total is what they owe.
--
-- Lines are NOT capped. Every other consolidated read in this schema bounds what
-- it sends (5.15), but a statement that omits some of what is owed is not a
-- shorter statement, it is a wrong one. The count is bounded by the tenancy's
-- own length in any case.
-- =============================================================================
create or replace function public.get_tenant_statement(p_tenant_id uuid)
returns jsonb
language sql
stable
security invoker
set search_path = public, pg_temp
as $$
  with tenant as (
    select t.id, t.name, t.phone, t.email
    from public.tenants t
    where t.id = p_tenant_id
  ),
  -- RLS decides which of the tenant's agreements the caller may see. A manager
  -- with one of a tenant's three units gets a statement for that one.
  scoped_leases as (
    select l.id as lease_id, l.unit_id, l.status, l.start_date, l.created_at,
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
  -- What each agreement raised and what was paid into it, so a credit can be
  -- reported rather than silently absorbed.
  lease_totals as (
    select sl.lease_id,
           coalesce(sum(s.amount), 0)::numeric(14, 2)      as total_due,
           coalesce(sum(s.outstanding), 0)::numeric(14, 2) as outstanding,
           min(s.due_date) filter (where s.outstanding > 0) as oldest_unpaid
    from scoped_leases sl
    left join settled s on s.lease_id = sl.lease_id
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

    'agreements', coalesce((
      select jsonb_agg(jsonb_build_object(
               'lease_id',       sl.lease_id,
               'unit_label',     sl.unit_label,
               'property_name',  sl.property_name,
               'property_address', sl.property_address,
               'lease_status',   sl.status,
               'outstanding',    lt.outstanding,
               'oldest_unpaid_due_date', lt.oldest_unpaid,
               -- Whatever the payments pool still had after the last line.
               'credit', greatest(p.amount - lt.total_due, 0),
               'lines', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'rent_due_id',  s.rent_due_id,
                          'kind',         s.kind,
                          'label',        s.label,
                          'period_start', s.period_start,
                          'due_date',     s.due_date,
                          'amount',       s.amount,
                          'covered',      s.covered,
                          'outstanding',  s.outstanding)
                          order by s.due_date, s.period_start, s.kind,
                                   coalesce(s.label, ''))
                 from settled s
                 where s.lease_id = sl.lease_id
                   -- "Everything pending": a line that is settled is not part of
                   -- what is owed, and listing it would bury what is.
                   and s.outstanding > 0
               ), '[]'::jsonb)
             ) order by lt.outstanding desc, sl.unit_label)
      from scoped_leases sl
      join lease_totals lt on lt.lease_id = sl.lease_id
      join paid p on p.lease_id = sl.lease_id
    ), '[]'::jsonb),

    -- Floored per agreement, then summed. See the note at the top.
    'total_outstanding', coalesce((select sum(outstanding) from lease_totals), 0),
    'total_credit', coalesce((
      select sum(greatest(p.amount - lt.total_due, 0))
      from lease_totals lt join paid p on p.lease_id = lt.lease_id
    ), 0),
    'oldest_unpaid_due_date', (select min(oldest_unpaid) from lease_totals)
  )
  from tenant t;
$$;

comment on function public.get_tenant_statement(uuid) is
  'Everything a tenant still owes, line by line, across every agreement the caller can see. Totals are floored per agreement before summing, so a credit on one never cancels arrears on another.';

revoke all on function public.get_tenant_statement(uuid) from public;
grant execute on function public.get_tenant_statement(uuid) to authenticated, service_role;
