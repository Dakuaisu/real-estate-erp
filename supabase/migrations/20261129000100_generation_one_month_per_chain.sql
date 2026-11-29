-- =============================================================================
-- 20261129000100_generation_one_month_per_chain.sql
--
-- A renewal chain is one tenancy, so each month is raised on one agreement in it.
-- generate_rent_dues broke that in two ways:
--
--   1. Every lease's anchor, and the predecessor floor inside it, was computed in
--      the cursor's select list, from the snapshot taken when the loop opened. A
--      month raised on the outgoing agreement during a run was invisible to its
--      replacement in that same run, so a changeover month reached on both sides
--      in one run (equal due days, a missed night, "Raise it now") was raised on
--      both, along with every recurring charge renew_lease copied across.
--   2. The floor only ever stops the replacement. A renewal with an earlier due
--      day raises the changeover month first, and the outgoing agreement raised
--      it again when its own due day came.
--
-- Patched against the deployed definition, which has been rewritten in the
-- catalog many times; restating it from any .sql file would revert those.
-- =============================================================================

do $gen$
declare
  v_def text;
  v_patch text[][] := array[
    [
      E'  v_earliest     date;\n',
      E'  v_earliest     date;\n'
      || E'  v_ceiling      date;\n'
    ],
    [
      E'    select l.id, l.due_day, l.start_date, l.end_date,\n'
      || E'           -- The anchor: where this agreement\'s billing actually starts. First\n'
      || E'           -- month already billed if there is one, otherwise the month the\n'
      || E'           -- tenancy began, otherwise nothing — see note 2.\n'
      || E'           public.lease_billing_anchor(l.id, l.start_date, l.renewed_from_lease_id) as anchor\n'
      || E'    from public.leases l\n',
      E'    select l.id, l.due_day, l.start_date, l.end_date, l.renewed_from_lease_id\n'
      || E'    from public.leases l\n'
      || E'    -- How many agreements this one renews, directly or through others.\n'
      || E'    left join lateral (\n'
      || E'      with recursive up as (\n'
      || E'        select l.renewed_from_lease_id as id, 1 as depth\n'
      || E'         where l.renewed_from_lease_id is not null\n'
      || E'        union all\n'
      || E'        select p.renewed_from_lease_id, up.depth + 1\n'
      || E'          from up join public.leases p on p.id = up.id\n'
      || E'         where p.renewed_from_lease_id is not null and up.depth < 50\n'
      || E'      )\n'
      || E'      select coalesce(max(up.depth), 0) as depth from up\n'
      || E'    ) chain on true\n'
    ],
    [
      E'           and l.end_date >= (v_this_month - interval \'12 months\')::date)\n'
      || E'  loop\n',
      E'           and l.end_date >= (v_this_month - interval \'12 months\')::date)\n'
      || E'    -- Oldest agreement in a chain first, so a changeover month reached on\n'
      || E'    -- both sides in one run goes where two separate nights would put it.\n'
      || E'    order by chain.depth, l.id\n'
      || E'  loop\n'
    ],
    [
      E'        coalesce(r.anchor, v_this_month)\n',
      E'        -- The anchor: where this agreement\'s billing actually starts. First\n'
      || E'        -- month already billed if there is one, otherwise the month the\n'
      || E'        -- tenancy began, otherwise nothing — see note 2. Read here, not in\n'
      || E'        -- the cursor, so it sees what this run has raised on earlier leases.\n'
      || E'        coalesce(public.lease_billing_anchor(r.id, r.start_date, r.renewed_from_lease_id), v_this_month)\n'
    ],
    [
      E'      );\n'
      || E'    end if;\n'
      || E'\n'
      || E'    -- Oldest month first,',
      E'      );\n'
      || E'    end if;\n'
      || E'\n'
      || E'    -- The mirror of the floor: never at or after the first month a later\n'
      || E'    -- agreement in the chain has raised.\n'
      || E'    with recursive down as (\n'
      || E'      select s.id, 1 as depth\n'
      || E'        from public.leases s\n'
      || E'       where s.renewed_from_lease_id = r.id\n'
      || E'      union all\n'
      || E'      select s.id, down.depth + 1\n'
      || E'        from down join public.leases s on s.renewed_from_lease_id = down.id\n'
      || E'       where down.depth < 50\n'
      || E'    )\n'
      || E'    select min(rp.period_start) into v_ceiling\n'
      || E'      from public.rent_periods rp\n'
      || E'     where rp.lease_id in (select down.id from down);\n'
      || E'\n'
      || E'    -- Oldest month first,'
    ],
    [
      E'         or (r.end_date is not null and r.end_date < v_period_start) then\n'
      || E'        continue;\n'
      || E'      end if;\n',
      E'         or (r.end_date is not null and r.end_date < v_period_start) then\n'
      || E'        continue;\n'
      || E'      end if;\n'
      || E'\n'
      || E'      if v_period_start >= v_ceiling then\n'
      || E'        continue;\n'
      || E'      end if;\n'
    ]
  ];
  v_hits int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  if position('v_ceiling' in v_def) > 0 then
    raise notice 'generate_rent_dues already raises one month per renewal chain; nothing to do.';
    return;
  end if;

  for i in 1 .. array_length(v_patch, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_patch[i][1], ''))) / length(v_patch[i][1]);
    if v_hits <> 1 then
      raise exception
        'generate_rent_dues: patch % expected its text exactly once and found it % times. Refusing to guess.',
        i, v_hits;
    end if;
    v_def := replace(v_def, v_patch[i][1], v_patch[i][2]);
  end loop;

  execute v_def;
end
$gen$;
