-- =============================================================================
-- 20261129000200_rent_tick_stamped_and_pinned.sql
--
-- Since rent amounts were retired, the tick is the only record that rent
-- arrived: who said so, and when. enforce_rent_period_scope protected the "who"
-- only at the moment of ticking, and never the "when":
--
--   * a new tick kept whatever settled_at the client sent, so a phone with a
--     wrong clock, or a hand-written request, dated it;
--   * on a month already ticked, a manager could change settled_at or
--     settled_by freely — re-date the tick, or file it under somebody else.
--
-- Now a tick is stamped with the database clock for every person, and a
-- manager may annotate a ticked month but not re-date or re-assign it. The
-- owner keeps undo. Patched against the deployed definition
-- (20260905000200), not restated.
-- =============================================================================

do $scope$
declare
  v_def text;
  v_patch text[][] := array[
    [
      E'  if v_role = \'owner_admin\' then\n'
      || E'    if v_newly_settled and new.settled_by is null then\n',
      E'  -- A tick is dated by the database, never by the clock of whoever clicked.\n'
      || E'  if v_newly_settled then\n'
      || E'    new.settled_at := now();\n'
      || E'  end if;\n'
      || E'\n'
      || E'  if v_role = \'owner_admin\' then\n'
      || E'    if v_newly_settled and new.settled_by is null then\n'
    ],
    [
      E'    raise exception \'Only the owner can undo a rent tick\' using errcode = \'42501\';\n'
      || E'  end if;\n',
      E'    raise exception \'Only the owner can undo a rent tick\' using errcode = \'42501\';\n'
      || E'  end if;\n'
      || E'\n'
      || E'  -- Once made, a tick says who reported the money and when. A manager may\n'
      || E'  -- annotate it, not re-date it or file it under somebody else.\n'
      || E'  if old.settled_at is not null\n'
      || E'     and (new.settled_at is distinct from old.settled_at\n'
      || E'          or new.settled_by is distinct from old.settled_by)\n'
      || E'  then\n'
      || E'    raise exception \'A rent tick cannot be re-dated or re-assigned. Ask the owner to undo it\'\n'
      || E'      using errcode = \'42501\';\n'
      || E'  end if;\n'
    ]
  ];
  v_hits int;
begin
  select pg_get_functiondef(p.oid) into v_def
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'enforce_rent_period_scope';

  if position('cannot be re-dated or re-assigned' in v_def) > 0 then
    raise notice 'enforce_rent_period_scope already stamps and pins rent ticks; nothing to do.';
    return;
  end if;

  for i in 1 .. array_length(v_patch, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_patch[i][1], ''))) / length(v_patch[i][1]);
    if v_hits <> 1 then
      raise exception
        'enforce_rent_period_scope: patch % expected its text exactly once and found it % times. Refusing to guess.',
        i, v_hits;
    end if;
    v_def := replace(v_def, v_patch[i][1], v_patch[i][2]);
  end loop;

  execute v_def;
end
$scope$;
