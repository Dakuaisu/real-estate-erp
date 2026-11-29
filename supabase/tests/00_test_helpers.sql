-- =============================================================================
-- 00_test_helpers.sql
-- Assertion + fixture helpers shared by the test files.
--
-- Safe to run against a real Supabase project as well as the local harness.
-- Run supabase/tests/99_drop_test_helpers.sql afterwards to remove them again.
-- =============================================================================

create sequence if not exists public._test_seq;

create or replace function public._assert(p_label text, p_ok boolean, p_detail text default null)
returns void
language plpgsql
as $$
begin
  if p_ok then
    raise notice 'ok    %', p_label;
  else
    raise exception 'FAILED: % %', p_label, coalesce(' -> ' || p_detail, '');
  end if;
end;
$$;

create or replace function public._assert_num(p_label text, p_actual numeric, p_expected numeric)
returns void
language plpgsql
as $$
begin
  perform public._assert(
    p_label,
    coalesce(p_actual, -999999) = coalesce(p_expected, -999999),
    format('expected %s, got %s', p_expected, p_actual)
  );
end;
$$;

create or replace function public._assert_text(p_label text, p_actual text, p_expected text)
returns void
language plpgsql
as $$
begin
  perform public._assert(
    p_label,
    coalesce(p_actual, '<null>') = coalesce(p_expected, '<null>'),
    format('expected %L, got %L', p_expected, p_actual)
  );
end;
$$;

-- Asserts that a statement is rejected outright (RLS WITH CHECK violation,
-- missing grant, or a guard trigger raising). Note that a statement merely
-- FILTERED by an RLS USING clause is not an error — it affects zero rows — so
-- those cases are asserted on row_count instead.
create or replace function public._assert_denied(p_label text, p_sql text)
returns void
language plpgsql
as $$
begin
  begin
    execute p_sql;
  exception
    when others then
      raise notice 'ok    % [denied: %]', p_label, left(replace(sqlerrm, E'\n', ' '), 90);
      return;
  end;
  raise exception 'FAILED: % -> statement was ALLOWED but must be denied: %', p_label, p_sql;
end;
$$;

-- Asserts that a write statement is silently filtered to zero rows by an RLS
-- USING clause (the other way RLS denies something).
create or replace function public._assert_no_rows(p_label text, p_sql text)
returns void
language plpgsql
as $$
declare
  v_n int;
begin
  execute p_sql;
  get diagnostics v_n = row_count;
  perform public._assert(p_label, v_n = 0, format('row_count=%s', v_n));
end;
$$;

create or replace function public._assert_rows(p_label text, p_sql text, p_expected int)
returns void
language plpgsql
as $$
declare
  v_n int;
begin
  execute p_sql;
  get diagnostics v_n = row_count;
  perform public._assert(p_label, v_n = p_expected, format('row_count=%s, expected %s', v_n, p_expected));
end;
$$;


-- -----------------------------------------------------------------------------
-- Fixture builders
-- -----------------------------------------------------------------------------

-- property + unit + tenant + lease in one call; returns the lease id.
create or replace function public._mk_lease(
  p_label       text,
  p_rent        numeric,
  p_due_day     int,
  p_property_id uuid default null
)
returns uuid
language plpgsql
as $$
declare
  v_prop   uuid;
  v_unit   uuid;
  v_tenant uuid;
  v_lease  uuid;
  v_n      int := nextval('public._test_seq');
begin
  if p_property_id is null then
    insert into public.properties (name, type, address)
    values (p_label || ' Property', 'residential', '1 Test Road, Mumbai')
    returning id into v_prop;
  else
    v_prop := p_property_id;
  end if;

  insert into public.units (property_id, label)
  values (v_prop, p_label || ' Unit')
  returning id into v_unit;

  insert into public.tenants (name, phone)
  values (p_label || ' Tenant', '+9190' || lpad(v_n::text, 8, '0'))
  returning id into v_tenant;

  insert into public.leases (unit_id, tenant_id, due_day)
  values (v_unit, v_tenant, p_due_day)
  returning id into v_lease;

  return v_lease;
end;
$$;

-- One rent_due covering the whole calendar month containing p_month.
create or replace function public._mk_due(
  p_lease   uuid,
  p_month   date,
  p_amount  numeric,
  p_due_day int default 5
)
returns uuid
language plpgsql
as $$
declare
  v_start date := date_trunc('month', p_month)::date;
  v_end   date := (date_trunc('month', p_month) + interval '1 month' - interval '1 day')::date;
  v_id    uuid;
begin
  insert into public.rent_dues (lease_id, period_start, period_end, due_date, amount)
  values (p_lease, v_start, v_end,
          (v_start + (least(p_due_day, extract(day from v_end)::int) - 1))::date,
          p_amount)
  returning id into v_id;
  return v_id;
end;
$$;

-- One rent_periods REMINDER covering the whole calendar month containing
-- p_month. The counterpart to _mk_due, and the one to reach for whenever a
-- fixture needs "this lease has already been billed for that month": since
-- 20260822000500 generation writes here, and lease_billing_anchor /
-- lease_predecessor_floor read here. A fixture that seeds rent_dues instead
-- leaves the anchor null, and catch-up quietly re-raises months the lease was
-- loaded with.
create or replace function public._mk_period(
  p_lease   uuid,
  p_month   date,
  p_due_day int default 5
)
returns uuid
language plpgsql
as $$
declare
  v_start date := date_trunc('month', p_month)::date;
  v_end   date := (date_trunc('month', p_month) + interval '1 month' - interval '1 day')::date;
  v_id    uuid;
begin
  insert into public.rent_periods (lease_id, period_start, period_end, due_date)
  values (p_lease, v_start, v_end,
          (v_start + (least(p_due_day, extract(day from v_end)::int) - 1))::date)
  returning id into v_id;
  return v_id;
end;
$$;

-- Projects a balance result down to just the allocation shape, dropping ids so
-- two structurally identical allocations can be compared directly.
create or replace function public._alloc_shape(p_balance jsonb)
returns text
language sql
as $$
  select coalesce(
    (select jsonb_agg(jsonb_build_object(
              'due_date',    p->>'due_date',
              'amount',      p->>'amount',
              'covered',     p->>'covered',
              'outstanding', p->>'outstanding',
              'status',      p->>'status'))
     from jsonb_array_elements(p_balance->'periods') p),
    '[]'::jsonb)::text
    || ' | outstanding=' || (p_balance->>'total_outstanding')
    || ' credit='       || (p_balance->>'credit');
$$;


-- ---------------------------------------------------------------------------
-- The helpers above are created after 20260803000300 has taken PUBLIC EXECUTE
-- off new functions, and most of them are called while the session is switched
-- to `authenticated` — that is the point of the RLS suite. So they need the
-- grant back explicitly.
--
-- Only the `_`-prefixed test scaffolding, and only here: these functions do not
-- exist in a real database, and 02_rls_test.sql excludes the same prefix from
-- its "anon can execute nothing in public" sweep for exactly that reason.
-- ---------------------------------------------------------------------------
do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as signature
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and left(p.proname, 1) = '_'
  loop
    execute format('grant execute on function %s to public', fn.signature);
  end loop;
end;
$$;
