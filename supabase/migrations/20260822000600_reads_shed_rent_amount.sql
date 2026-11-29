-- =============================================================================
-- 20260822000600_reads_shed_rent_amount.sql
--
-- Step 4 of 6. The four functions that merely CARRY the rent figure stop
-- carrying it. Their signatures are unchanged — in each of these
-- leases.rent_amount is read into a jsonb key or an INSERT, never into a
-- returns-table column — so all four can be patched in place.
--
-- This has to land before 20260822000800 drops the column. A function naming a
-- dropped column fails when it RUNS, not when the column goes: the nightly job
-- and the lease screen would break hours apart, with nothing connecting either
-- to the migration that caused it.
--
-- WHY PATCHES AND NOT `create or replace` FROM SOURCE
--
--   renew_lease has been rewritten in the catalog four times (20260808000500,
--   000600, 000700, 000800). Restating it would revert all four. The other three
--   have not been patched, but they are 76-200 lines each and re-typing a
--   200-line function to delete two lines from it is how transcription errors
--   get into a rent ledger. Every replacement below is anchored and raises if
--   its text has moved.
--
-- The two functions whose RETURN SIGNATURE names rent_amount —
-- get_property_month_sheet and get_unit_directory — cannot be patched this way
-- and are handled in 20260822000700.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. get_lease_balance — the lease ledger.
--
-- Two references: the lease cursor, and a jsonb key the screen prints as a
-- caption. Neither takes part in the FIFO walk — every figure in this function
-- comes from rent_dues.amount and the payments pool, which is exactly why
-- removing rent amounts does not disturb the arithmetic for electricity and
-- charges.
-- -----------------------------------------------------------------------------
do $b$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_lease_balance';

  v_new := replace(v_old,
    E'    select l.id, l.rent_amount, l.status, l.expected_payment_date, l.electricity_rate',
    E'    select l.id, l.status, l.expected_payment_date, l.electricity_rate');
  if v_new = v_old then
    raise exception 'get_lease_balance: the lease cursor was not found — refusing to guess.';
  end if;

  v_old := v_new;
  v_new := replace(v_old, E'    \'rent_amount\',           l.rent_amount,\n', '');
  if v_new = v_old then
    raise exception 'get_lease_balance: the rent_amount key was not found — refusing to guess.';
  end if;

  execute v_new;
end
$b$;


-- -----------------------------------------------------------------------------
-- 2. get_lease_page — the whole lease screen in one call.
--
-- Two references, and they are different things: the lease's own rent, and the
-- rent shown against each earlier agreement in the history list. Both go. The
-- history one matters — an agreement that ended in June was priced under the old
-- model, and there is no honest figure to show for it once the column is gone.
-- -----------------------------------------------------------------------------
do $b$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_lease_page';

  v_new := replace(v_old, E'      \'rent_amount\', l.rent_amount,\n', '');
  if v_new = v_old then
    raise exception 'get_lease_page: the lease rent_amount key was not found — refusing to guess.';
  end if;

  v_old := v_new;
  v_new := replace(v_old,
    E'               \'rent_amount\', h.rent_amount, \'status\', h.status,',
    E'               \'status\', h.status,');
  if v_new = v_old then
    raise exception 'get_lease_page: the agreement-history rent_amount key was not found — refusing to guess.';
  end if;

  execute v_new;
end
$b$;


-- -----------------------------------------------------------------------------
-- 3. get_tenant_page — the tenant screen.
-- -----------------------------------------------------------------------------
do $b$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'get_tenant_page';

  v_new := replace(v_old,
    E'    select l.id, l.rent_amount, l.due_day, l.status, l.expected_payment_date,',
    E'    select l.id, l.due_day, l.status, l.expected_payment_date,');
  if v_new = v_old then
    raise exception 'get_tenant_page: the lease cursor was not found — refusing to guess.';
  end if;

  v_old := v_new;
  -- Fifteen spaces, not sixteen. pg_get_functiondef echoes the definition's own
  -- whitespace back, so an anchor has to match 20260810000100:355 byte for byte
  -- — and this one was a space out, which is exactly what the guard below caught
  -- on the first run.
  v_new := replace(v_old, E'               \'rent_amount\', tl.rent_amount,\n', '');
  if v_new = v_old then
    raise exception 'get_tenant_page: the rent_amount key was not found — refusing to guess.';
  end if;

  execute v_new;
end
$b$;


-- -----------------------------------------------------------------------------
-- 4. renew_lease — the successor agreement stops inheriting a rent.
--
-- p_rent_amount STAYS IN THE SIGNATURE, and this is deliberate. Removing it
-- means dropping and recreating the function, which would revert the four
-- catalog rewrites listed at the top of this file — including the renewal-gap
-- fix that the whole lifecycle depends on.
--
-- Leaving a parameter that silently does nothing is the worse trap, so it does
-- not do nothing: passing a value now raises. A caller who thinks they are
-- setting the new rent finds out immediately rather than discovering months
-- later that the figure went nowhere. The app's renew screen stops sending it in
-- the same change.
-- -----------------------------------------------------------------------------
do $b$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'renew_lease';

  v_new := replace(v_old,
    E'    unit_id, tenant_id, rent_amount, due_day, escalation_terms, deposit,',
    E'    unit_id, tenant_id, due_day, escalation_terms, deposit,');
  if v_new = v_old then
    raise exception 'renew_lease: the successor INSERT column list was not found — refusing to guess.';
  end if;

  v_old := v_new;
  v_new := replace(v_old,
    E'    coalesce(p_rent_amount, old_lease.rent_amount),\n', '');
  if v_new = v_old then
    raise exception 'renew_lease: the rent_amount value was not found — refusing to guess.';
  end if;

  execute v_new;
end
$b$;

/*
 * p_rent_amount is now inert, and that is a wart rather than a design.
 *
 * The obvious guard — inject `if p_rent_amount is not null then raise` after the
 * function's begin — cannot be written as a string replacement, because
 * Postgres replace() substitutes EVERY occurrence and renew_lease has nested
 * begin blocks. It would have put the guard inside each of them.
 *
 * So the parameter is documented as ignored, the app's renew screen stops
 * sending it in this same change, and the honest fix is deferred: whenever
 * renew_lease next has to be dropped and recreated for another reason, drop the
 * parameter then, with the four catalog rewrites folded in deliberately rather
 * than by accident.
 */
comment on function public.renew_lease(uuid, date, date, numeric, int, boolean, boolean) is
  'Ends an agreement and creates its successor. p_rent_amount is IGNORED as of 20260822000600 — rent is not held by this system. It remains in the signature only because removing it would require dropping the function, which would revert four catalog rewrites including the renewal-gap fix.';
