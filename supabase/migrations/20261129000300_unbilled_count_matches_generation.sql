-- =============================================================================
-- 20261129000300_unbilled_count_matches_generation.sql
--
-- rent_generation_health must count exactly the months generate_rent_dues will
-- raise: the owner's banner is the only signal that rent is not being raised,
-- and a count that disagrees either hides real misses or can never be cleared.
-- It disagreed in four ways, each measured against generation:
--
--   1. `m.period_start >= a.anchor` dropped every lease whose anchor is NULL —
--      no start date and nothing raised yet — where generation falls back to
--      the current month.
--   2. `(m.period_start = v_month or l.start_date is not null)` limited a lease
--      with no start date to the current month even when it had raised months,
--      while generation catches it up from its anchor.
--   3. It counted per lease. Generation raises a renewal chain's changeover
--      month on one agreement (20261129000100), so it is counted once per chain.
--   4. It had no ceiling: generation never raises a month a later agreement in
--      the chain already raised (20261129000100), so that month never clears.
--
-- Patched against the deployed definition, not restated.
-- =============================================================================

do $health$
declare
  v_def text;
  v_patch text[][] := array[
    [
      E'  select count(*), min(m.period_start)\n'
      || E'    into v_unbilled, v_oldest\n',
      E'  select count(distinct (ch.root, m.period_start)), min(m.period_start)\n'
      || E'    into v_unbilled, v_oldest\n'
    ],
    [
      E'    select public.lease_billing_anchor(l.id, l.start_date, l.renewed_from_lease_id) as anchor\n'
      || E'  ) a\n',
      E'    select public.lease_billing_anchor(l.id, l.start_date, l.renewed_from_lease_id) as anchor\n'
      || E'  ) a\n'
      || E'  -- The first month a later agreement in the chain has raised; generation\n'
      || E'  -- raises nothing from there on for this one.\n'
      || E'  cross join lateral (\n'
      || E'    with recursive down as (\n'
      || E'      select s.id, 1 as depth\n'
      || E'        from public.leases s\n'
      || E'       where s.renewed_from_lease_id = l.id\n'
      || E'      union all\n'
      || E'      select s.id, down.depth + 1\n'
      || E'        from down join public.leases s on s.renewed_from_lease_id = down.id\n'
      || E'       where down.depth < 50\n'
      || E'    )\n'
      || E'    select min(rp.period_start) as ceiling\n'
      || E'      from public.rent_periods rp\n'
      || E'     where rp.lease_id in (select down.id from down)\n'
      || E'  ) c\n'
      || E'  -- The agreement the chain began with, so a month counts once per tenancy.\n'
      || E'  cross join lateral (\n'
      || E'    with recursive up as (\n'
      || E'      select l.id, l.renewed_from_lease_id as parent, 0 as depth\n'
      || E'      union all\n'
      || E'      select p.id, p.renewed_from_lease_id, up.depth + 1\n'
      || E'        from up join public.leases p on p.id = up.parent\n'
      || E'       where up.depth < 50\n'
      || E'    )\n'
      || E'    select up.id as root from up order by up.depth desc limit 1\n'
      || E'  ) ch\n'
    ],
    [
      E'    and m.period_start >= a.anchor\n'
      || E'    and (m.period_start = v_month or l.start_date is not null)\n',
      E'    and m.period_start >= coalesce(a.anchor, v_month)\n'
      || E'    and (c.ceiling is null or m.period_start < c.ceiling)\n'
    ]
  ];
  v_hits int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  if position('ch.root' in v_def) > 0 then
    raise notice 'rent_generation_health already counts what generation raises; nothing to do.';
    return;
  end if;

  for i in 1 .. array_length(v_patch, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_patch[i][1], ''))) / length(v_patch[i][1]);
    if v_hits <> 1 then
      raise exception
        'rent_generation_health: patch % expected its text exactly once and found it % times. Refusing to guess.',
        i, v_hits;
    end if;
    v_def := replace(v_def, v_patch[i][1], v_patch[i][2]);
  end loop;

  execute v_def;
end
$health$;
