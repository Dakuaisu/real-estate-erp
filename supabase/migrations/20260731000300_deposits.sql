-- =============================================================================
-- 20260731000300_deposits.sql
-- The security deposit as a ledger rather than a status field.
--
-- Deliberately NOT part of rent_dues, and deliberately not settled by the FIFO
-- walk. A deposit is the landlord holding the tenant's money; rent arrears are
-- the tenant owing the landlord's. Putting them in one pool would let a deposit
-- receipt silently pay off rent, and let rent arrears eat a deposit that is
-- supposed to be returned. They are different money and they stay apart.
--
-- leases.deposit is the AGREED figure and keeps its meaning. What is actually
-- held is the sum of the entries below, which is why "agreed 2,00,000 but only
-- 1,50,000 ever arrived" is representable — a status column could not say that.
-- Nothing here is stored as a derived total; held, refunded and status all come
-- out of get_lease_deposit().
-- =============================================================================

do $$ begin
  create type deposit_entry_kind as enum
    ('received', 'deduction', 'refund', 'adjustment');
exception when duplicate_object then null; end $$;

create table if not exists public.deposit_entries (
  id          uuid primary key default gen_random_uuid(),
  lease_id    uuid not null references public.leases (id) on delete cascade,
  kind        deposit_entry_kind not null,
  -- Signed by kind rather than by the number: 'received' adds, 'deduction' and
  -- 'refund' subtract, and only 'adjustment' may be negative. Storing a negative
  -- refund would be a second way to spell a receipt, and two spellings of the
  -- same fact is how ledgers stop adding up.
  amount      numeric(14, 2) not null,
  occurred_on date not null,
  -- What the deduction was for. Required for a deduction specifically: an
  -- unexplained deduction from someone's deposit is the one entry that will be
  -- argued about later.
  reason      text,
  mode        text,
  recorded_by uuid references public.profiles (id) on delete set null,
  recorded_at timestamptz not null default now(),

  constraint deposit_entries_amount_chk check (
    case
      when kind = 'adjustment' then amount <> 0
      else amount > 0
    end
  ),
  constraint deposit_entries_not_future_chk check (occurred_on <= current_date),
  constraint deposit_entries_reason_chk check (
    kind <> 'deduction' or (reason is not null and btrim(reason) <> '')
  )
);

create index if not exists deposit_entries_lease_idx
  on public.deposit_entries (lease_id, occurred_on desc);

comment on table public.deposit_entries is
  'Movements of the security deposit. The held balance and the deposit status are always derived from these rows, never stored.';


-- -----------------------------------------------------------------------------
-- get_lease_deposit(lease_id) — the whole deposit position in one call.
--
-- SECURITY INVOKER, so a manager asking about a lease outside their assignments
-- gets NULL back rather than another property's figures — the same shape
-- get_lease_balance() uses.
-- -----------------------------------------------------------------------------
create or replace function public.get_lease_deposit(p_lease_id uuid)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public, pg_temp
as $$
declare
  v_agreed     numeric(14, 2);
  v_received   numeric(14, 2) := 0;
  v_deducted   numeric(14, 2) := 0;
  v_refunded   numeric(14, 2) := 0;
  v_adjusted   numeric(14, 2) := 0;
  v_held       numeric(14, 2);
  v_refund_date date;
  v_status     text;
  v_entries    jsonb;
begin
  -- RLS-filtered: not found => the lease does not exist, or is not visible.
  select l.deposit into v_agreed
  from public.leases l
  where l.id = p_lease_id;

  if not found then
    return null;
  end if;

  select
    coalesce(sum(amount) filter (where kind = 'received'),   0),
    coalesce(sum(amount) filter (where kind = 'deduction'),  0),
    coalesce(sum(amount) filter (where kind = 'refund'),     0),
    coalesce(sum(amount) filter (where kind = 'adjustment'), 0),
    max(occurred_on) filter (where kind = 'refund')
  into v_received, v_deducted, v_refunded, v_adjusted, v_refund_date
  from public.deposit_entries
  where lease_id = p_lease_id;

  v_held := v_received + v_adjusted - v_deducted - v_refunded;

  v_status := case
    when v_received = 0                              then 'not_received'
    when v_held <= 0                                 then 'settled'
    when v_agreed is not null and v_received < v_agreed then 'part_received'
    else 'held'
  end;

  select coalesce(jsonb_agg(e order by e.occurred_on desc, e.recorded_at desc), '[]'::jsonb)
  into v_entries
  from (
    select id, kind, amount, occurred_on, reason, mode, recorded_at
    from public.deposit_entries
    where lease_id = p_lease_id
  ) e;

  return jsonb_build_object(
    'lease_id',    p_lease_id,
    'agreed',      v_agreed,
    'received',    v_received,
    'deducted',    v_deducted,
    'refunded',    v_refunded,
    'adjusted',    v_adjusted,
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
  'Security deposit position for a lease: agreed, received, deducted, refunded, currently held, and the entries behind them. All derived.';


-- -----------------------------------------------------------------------------
-- Access. Recording a receipt is the same act as logging a payment, so it is the
-- same two roles. Deleting an entry rewrites the held balance, so it is the
-- owner's — correcting a wrong figure is an update, which both roles can do.
-- -----------------------------------------------------------------------------
alter table public.deposit_entries enable row level security;

drop policy if exists deposit_entries_select on public.deposit_entries;
create policy deposit_entries_select on public.deposit_entries
  for select to authenticated
  using (public.can_access_lease(lease_id));

drop policy if exists deposit_entries_insert on public.deposit_entries;
create policy deposit_entries_insert on public.deposit_entries
  for insert to authenticated
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
    and recorded_by = auth.uid()
  );

drop policy if exists deposit_entries_update on public.deposit_entries;
create policy deposit_entries_update on public.deposit_entries
  for update to authenticated
  using (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  )
  with check (
    public.current_app_role() in ('owner_admin', 'property_manager')
    and public.can_access_lease(lease_id)
  );

drop policy if exists deposit_entries_delete on public.deposit_entries;
create policy deposit_entries_delete on public.deposit_entries
  for delete to authenticated
  using (public.is_owner_admin());

drop trigger if exists audit_deposit_entries on public.deposit_entries;
create trigger audit_deposit_entries
  after insert or update or delete on public.deposit_entries
  for each row execute function public.audit_write();

revoke all on function public.get_lease_deposit(uuid) from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on public.deposit_entries from anon';
    execute 'revoke all on function public.get_lease_deposit(uuid) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant select, insert, update, delete on public.deposit_entries to authenticated';
    execute 'grant execute on function public.get_lease_deposit(uuid) to authenticated';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant select, insert, update, delete on public.deposit_entries to service_role';
    execute 'grant execute on function public.get_lease_deposit(uuid) to service_role';
  end if;
end $$;
