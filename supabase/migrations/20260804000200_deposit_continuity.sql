-- =============================================================================
-- 20260804000200_deposit_continuity.sql
--
-- A renewed agreement reported an already-paid deposit as never received.
--
-- Measured before this change:
--
--   OLD lease  status=held          held=300000.00  shortfall=0.00
--   NEW lease  status=not_received  held=0.00       shortfall=300000.00
--
-- renew_lease() copies the AGREED deposit onto the new agreement, while the
-- ledger deliberately stays with the term the money was received in — that is
-- what keeps the old agreement's history true. get_lease_deposit() then derived
-- everything from `deposit_entries where lease_id = this lease`, so the morning
-- after a renewal the screen asked staff to chase ₹3,00,000 the landlord has
-- been holding since the original tenancy.
--
-- The fix follows the money rather than the paperwork. A security deposit is
-- held for a TENANCY, not for a sheet of paper: renewing does not return it and
-- take it again. So the position is summed along the renewal chain — this
-- agreement and every agreement it was renewed from.
--
-- Ancestors only, never descendants. Opening the previous agreement still shows
-- what it held during its own term; it does not retroactively learn about money
-- received under a term that had not begun. That asymmetry is the same one the
-- rest of the lifecycle keeps: history stays true where it happened.
--
-- No data migration, and no synthetic ledger entries — option (a) of the three
-- the audit set out. (b) would have posted a fake refund and a fake receipt on
-- every renewal, which is a lie about cash movement in a ledger whose whole
-- value is that it records cash movement. (c) would have dropped the agreed
-- figure from the new term, which is a real term of the new agreement.
--
-- RLS is untouched: the function stays SECURITY INVOKER, so each ancestor's
-- entries are only summed if the caller may read that lease. A renewal chain
-- lives on one unit, so a manager assigned to that property sees the whole
-- chain; anyone who cannot see the earlier agreement simply does not get its
-- figures, which is the same answer they get everywhere else.
-- =============================================================================

create or replace function public.get_lease_deposit(p_lease_id uuid)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public, pg_temp
as $$
declare
  v_agreed      numeric(14, 2);
  v_received    numeric(14, 2) := 0;
  v_deducted    numeric(14, 2) := 0;
  v_refunded    numeric(14, 2) := 0;
  v_adjusted    numeric(14, 2) := 0;
  v_carried     numeric(14, 2) := 0;
  v_held        numeric(14, 2);
  v_refund_date date;
  v_status      text;
  v_entries     jsonb;
  v_chain       uuid[];
begin
  -- RLS-filtered: not found => the lease does not exist, or is not visible.
  select l.deposit into v_agreed
  from public.leases l
  where l.id = p_lease_id;

  if not found then
    return null;
  end if;

  -- This agreement and the ones it was renewed from. The depth cap is a
  -- backstop against a cycle in renewed_from_lease_id, which nothing should be
  -- able to create but which would otherwise spin forever; 60 terms is longer
  -- than any tenancy this system will see.
  with recursive chain as (
    select l.id, l.renewed_from_lease_id, 0 as depth
    from public.leases l
    where l.id = p_lease_id
    union all
    select prev.id, prev.renewed_from_lease_id, chain.depth + 1
    from chain
    join public.leases prev on prev.id = chain.renewed_from_lease_id
    where chain.depth < 60
  )
  select array_agg(id) into v_chain from chain;

  select
    coalesce(sum(amount) filter (where kind = 'received'),   0),
    coalesce(sum(amount) filter (where kind = 'deduction'),  0),
    coalesce(sum(amount) filter (where kind = 'refund'),     0),
    coalesce(sum(amount) filter (where kind = 'adjustment'), 0),
    max(occurred_on) filter (where kind = 'refund')
  into v_received, v_deducted, v_refunded, v_adjusted, v_refund_date
  from public.deposit_entries
  where lease_id = any (v_chain);

  -- What was already held when this agreement began, so the screen can say so
  -- rather than presenting inherited money as if it arrived today.
  select coalesce(sum(
           case kind
             when 'received'   then amount
             when 'adjustment' then amount
             when 'deduction'  then -amount
             when 'refund'     then -amount
           end), 0)
    into v_carried
  from public.deposit_entries
  where lease_id = any (v_chain)
    and lease_id <> p_lease_id;

  v_held := v_received + v_adjusted - v_deducted - v_refunded;

  v_status := case
    when v_received = 0                                 then 'not_received'
    when v_held <= 0                                    then 'settled'
    when v_agreed is not null and v_received < v_agreed then 'part_received'
    else 'held'
  end;

  select coalesce(jsonb_agg(e order by e.occurred_on desc, e.recorded_at desc), '[]'::jsonb)
  into v_entries
  from (
    select id, kind, amount, occurred_on, reason, mode, recorded_at,
           (lease_id <> p_lease_id) as earlier_agreement
    from public.deposit_entries
    where lease_id = any (v_chain)
  ) e;

  return jsonb_build_object(
    'lease_id',    p_lease_id,
    'agreed',      v_agreed,
    'received',    v_received,
    'deducted',    v_deducted,
    'refunded',    v_refunded,
    'adjusted',    v_adjusted,
    'carried_forward', v_carried,
    'held',        v_held,
    'shortfall',   case when v_agreed is null then null
                        else greatest(v_agreed - v_received, 0) end,
    'refund_date', v_refund_date,
    'status',      v_status,
    'entries',     v_entries
  );
end;
$$;

comment on function public.get_lease_deposit(uuid) is
  'Security deposit position for a lease, summed along the renewal chain (this agreement and the ones it was renewed from). A deposit is held for the tenancy, not for one sheet of paper. All derived.';
