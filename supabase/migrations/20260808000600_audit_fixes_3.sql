-- =============================================================================
-- 20260808000600_audit_fixes_3.sql
--
-- The third audit in a day, and the honest summary is that four of the defects
-- below were introduced by the second one. 20260808000500 fixed a real
-- double-billing bug by adding a unique index and an ON CONFLICT DO UPDATE, and
-- in doing so: left the index it was replacing in place (so renaming a charge
-- now aborts the nightly job for the WHOLE portfolio), turned the routine
-- current-month path into a re-pricing path (so amending a charge rewrites a
-- month tenants have already paid), and over-reached on uniqueness.
--
-- The cause is one I should name rather than paper over. Each fix in that pass
-- was verified against the reproduction it was written for, and against the
-- existing suite. Neither of those asks "what ELSE now runs through this code
-- path" — and raise_charge_for_month is called from three places, only one of
-- which was in front of me. A reproduction proves a fix works. It does not
-- prove the fix is narrow.
--
-- So this migration deliberately makes the charge path SMALLER than it was
-- before, not larger: the special case goes inside the function where it can be
-- scoped to the one row it is about, and the index that tried to express it
-- declaratively is dropped.
--
--  1. BUG-001  the stale rent_dues_charge_uk was never dropped — renaming a
--              recurring charge aborts the nightly job portfolio-wide.
--  2. BUG-002  the nightly job re-prices the current month's charge lines.
--  3. BUG-009  the label index forbids two same-named one-off charges.
--  4. BUG-003  renewing before the old term ends leaves months billed by nobody.
--  5. BUG-008  the predecessor floor walks one hop and loses the floor entirely
--              when the intermediate agreement was never billed.
--  6. BUG-011  three body-level current_date calls the IST sweep did not reach.
--  7. BUG-015  renewal_status is not pinned by the lease column guard.
--  8. BUG-018  raise_charge_for_month reads c.due_day, which does not exist.
--  9. BUG-030  the lease column guard exempts the service-role key.
-- 10. BUG-006  expected_payment_date has no upper bound.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1 + 2 + 3 + 18. The charge path, made smaller.
--
-- 20260808000500 created rent_dues_charge_label_uk and never dropped
-- rent_dues_charge_uk. Both indexes were then live at once, and they disagree:
-- the new one keys on the label, the old one on the charge id. Rename a
-- recurring charge and the next run finds no label conflict, inserts, and
-- collides with the OLD index on the charge id. Reproduced:
--
--   BUG-001 nightly run after rename : ABORTED
--     (duplicate key value violates unique constraint "rent_dues_charge_uk")
--
-- generate_rent_dues is one plpgsql function and therefore one transaction, so
-- that 23505 does not skip a lease — it rolls back the ENTIRE nightly pass, for
-- every property, and does so again every night until somebody renames the
-- charge back. One typo corrected on one charge on one lease stops rent
-- generation for the whole portfolio.
--
-- The DO UPDATE was worse, because it worked. generate_rent_dues calls
-- raise_charge_for_month unconditionally for the current month on every run, so
-- the adoption path I wrote for a deleted-and-re-added rule was also the path
-- every ordinary night took. Reproduced:
--
--   August CAM as first raised : 3000.00
--   August CAM after tonight   : 4000.00   <<< re-priced
--
-- ASSUMPTIONS 3.15 says months already raised keep what they were raised with,
-- the same rule rent follows. A tenant who paid ₹53,000 in full is now ₹1,000 in
-- arrears and back on the follow-up list, and staff chase money nobody owes.
--
-- The fix is to stop expressing "adopt an orphan" as a conflict rule that every
-- caller inherits, and make it an explicit, separate statement that can only
-- touch a row whose rule is already gone:
--
--   * adopt at most ONE orphaned line — same lease, month and label, with no
--     rule behind it — and only then;
--   * otherwise insert exactly as before, with the ORIGINAL conflict target and
--     DO NOTHING, so a routine re-run cannot rewrite a billed month.
--
-- rent_dues_charge_label_uk is dropped with it. It also forbade two one-off
-- charges with the same name in one month, which is a thing the Add-a-charge
-- form allows on purpose and which no rule needs to prevent, and it would have
-- refused to install on any production database that already had a pair.
-- -----------------------------------------------------------------------------
drop index if exists public.rent_dues_charge_label_uk;

-- The index 20260808000500 should have dropped and did not. Superseded by the
-- explicit adoption below; keeping it is what makes a rename fatal.
drop index if exists public.rent_dues_charge_uk;
create unique index rent_dues_charge_uk
  on public.rent_dues (lease_id, period_start, lease_charge_id)
  where lease_charge_id is not null;

create or replace function public.raise_charge_for_month(p_charge_id uuid, p_period_start date)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  c          public.lease_charges%rowtype;
  v_end      date := (date_trunc('month', p_period_start) + interval '1 month' - interval '1 day')::date;
  v_due_date date;
  v_due_day  int;
  v_days     int;
  v_orphan   tid;
begin
  select lc.* into c from public.lease_charges lc where lc.id = p_charge_id;

  if not found or not c.active then
    return false;
  end if;

  if p_period_start < c.start_month
     or (c.end_month is not null and p_period_start > c.end_month) then
    return false;
  end if;

  select rd.due_date into v_due_date
  from public.rent_dues rd
  where rd.lease_id = c.lease_id
    and rd.period_start = p_period_start
    and rd.kind = 'rent';

  if v_due_date is null then
    -- BUG-018. This read `coalesce(c.due_day, 1)`, and lease_charges HAS NO
    -- due_day COLUMN — it never has. plpgsql resolves a %rowtype field on first
    -- execution of the statement, not at definition time, so the function
    -- installed cleanly and every test passed: this branch only runs when the
    -- month has no rent row, which the trigger path makes impossible and which
    -- generation only reaches for a charge on a lease whose rent was refused.
    -- It would have raised 42703 and aborted the nightly pass the first time a
    -- charge outlived its rent. The lease's own due day is what was meant.
    select l.due_day into v_due_day from public.leases l where l.id = c.lease_id;
    v_due_day  := coalesce(v_due_day, 1);
    v_days     := extract(day from v_end)::int;
    v_due_date := (date_trunc('month', p_period_start)::date + (least(v_due_day, v_days) - 1));
  end if;

  /*
   * Adoption, scoped to exactly the row it is for: same lease, same month, same
   * name, and NO rule behind it — which can only be true of a line whose rule
   * was deleted. ON DELETE SET NULL is what strands it, and remove-and-re-add is
   * the only way to correct an amount because the panel has no edit control, so
   * this path has to exist. It just must not be the path an ordinary night takes.
   *
   * ctid and LIMIT 1 because two same-named orphans in one month are reachable
   * (two one-off charges, both later orphaned); adopting both would put two rows
   * under one charge id and violate rent_dues_charge_uk. One is adopted, the
   * rest stay as the historical lines they are.
   */
  select rd.ctid into v_orphan
    from public.rent_dues rd
   where rd.lease_id = c.lease_id
     and rd.period_start = p_period_start
     and rd.kind = 'charge'
     and rd.label = c.name
     and rd.lease_charge_id is null
   limit 1;

  if v_orphan is not null then
    update public.rent_dues
       set lease_charge_id = c.id,
           amount          = c.amount,
           due_date        = v_due_date
     where ctid = v_orphan;
    return true;
  end if;

  insert into public.rent_dues
    (lease_id, period_start, period_end, due_date, amount, kind, label, lease_charge_id)
  values
    (c.lease_id, p_period_start, v_end, v_due_date, c.amount, 'charge', c.name, c.id)
  -- DO NOTHING, restored. The WHERE restates the partial index's predicate,
  -- without which Postgres cannot infer it.
  on conflict (lease_id, period_start, lease_charge_id) where lease_charge_id is not null
    do nothing;

  return true;
end;
$$;


-- -----------------------------------------------------------------------------
-- 4. An agreement whose term has not ended must still be billed.
--
-- renew_lease flips the outgoing agreement to status='ended' the moment the
-- renewal is recorded, while deliberately keeping its agreed end_date — which
-- is right, because the old term really does still run. But generation and the
-- health banner both select `where l.status = 'active'`, so between the renewal
-- and the new term's start date the months in between are billed by NOBODY: the
-- old agreement is filtered out by status, the new one by its start date.
--
-- Reproduced on the workflow the app itself nags people into. get_expiring_soon
-- surfaces a 30 September expiry from 2 August onwards; the renew form pre-fills
-- 1 October; and:
--
--   old lease status/end : ended / 2026-09-30
--   September rent rows  : 0        <<< never billed
--   owner banner unbilled: <NULL>
--
-- Silent, because rent_generation_health carries the same filter. Unrecoverable
-- in the app, because "Raise it now" carries it too, and re-opening the old
-- agreement is refused by leases_one_active_per_unit.
--
-- The cursor is widened to ended agreements whose end_date reaches the current
-- month or beyond. Narrow on purpose: an agreement whose term has ALREADY
-- expired is untouched, so this cannot retroactively raise rent on historical
-- tenancies when it first runs — which is a deployment risk, not a hypothetical,
-- on a database imported from spreadsheets. What it catches is exactly the
-- early-renewal gap: a term still running under a status that says otherwise.
--
-- Everything downstream already handles it. The per-period liveness test
-- (start_date > period_end, or end_date < period_start) skips months outside the
-- term, the anchor stops a month the predecessor billed being billed again, and
-- rent_dues_rent_uk is the backstop.
-- -----------------------------------------------------------------------------
do $gen$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'generate_rent_dues';

  v_new := replace(
    v_old,
    E'    from public.leases l\n    where l.status = \'active\'',
    E'    from public.leases l\n'
    || E'    where l.status = \'active\'\n'
    || E'       or (l.status = \'ended\' and l.end_date >= v_this_month)'
  );

  if v_new = v_old then
    raise exception 'generate_rent_dues: active-only cursor not found — refusing to leave the renewal gap open';
  end if;
  execute v_new;
end
$gen$;

do $health$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'rent_generation_health';

  -- The banner has to agree with generation, or the owner is told "all clear"
  -- about months generation is now willing to raise.
  --
  -- position(), not a length-difference count. My first attempt divided by the
  -- wrong string length — 20 for a 19-character needle — so a single genuine
  -- occurrence floored to zero and the migration refused to apply. Caught by
  -- running it; worth noting because a guard that miscounts is a guard that
  -- fails closed on correct input, which is the better failure but still a bug.
  if position('l.status = ''active''' in v_old) = 0 then
    raise exception 'rent_generation_health: active-only filter not found';
  end if;

  -- v_month here, not v_this_month: this function names it differently from
  -- generate_rent_dues, and the wrong name would install cleanly and fail at
  -- runtime on the owner's home screen.
  v_new := replace(
    v_old,
    'l.status = ''active''',
    '(l.status = ''active'' or (l.status = ''ended'' and l.end_date >= v_month))'
  );
  execute v_new;
end
$health$;


-- -----------------------------------------------------------------------------
-- 5. The predecessor floor walks the whole chain, not one hop.
--
-- lease_predecessor_floor takes max(period_start) over the immediate
-- predecessor's rent rows. 20260808000400 argued one hop is enough because the
-- chain is monotonic — each renewal's own anchor was bounded when it was billed.
-- That holds only for an intermediate agreement that WAS billed. Renew twice
-- inside one month — a re-sign corrected days later, which is ordinary — and the
-- middle agreement has no rent rows at all: max() over nothing is NULL,
-- greatest() ignores NULLs, and the floor vanishes. Reproduced:
--
--   September on A              : 50000.00
--   B rent rows (expect 0)      : 0
--   predecessor floor for C     : NULL   <<< floor lost
--   September rows across chain : 2      <<< double billed
--
-- Which is precisely the defect 20260808000400 exists to close, reached by a
-- different road. get_lease_deposit has walked this chain recursively since
-- 20260804000200; this now does the same, with the same depth cap, so a cycle
-- introduced by hand cannot loop for ever.
-- -----------------------------------------------------------------------------
create or replace function public.lease_predecessor_floor(p_lease_id uuid)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  with recursive chain as (
    select l.renewed_from_lease_id as lease_id, 1 as depth
      from public.leases l
     where l.id = p_lease_id
       and l.renewed_from_lease_id is not null
    union all
    select l.renewed_from_lease_id, c.depth + 1
      from chain c
      join public.leases l on l.id = c.lease_id
     where l.renewed_from_lease_id is not null
       and c.depth < 50
  )
  select (max(rd.period_start) + interval '1 month')::date
    from public.rent_dues rd
   where rd.lease_id in (select lease_id from chain)
     and rd.kind = 'rent';
$$;

revoke all on function public.lease_predecessor_floor(uuid) from public;
do $g$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to service_role';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'grant execute on function public.lease_predecessor_floor(uuid) to authenticated';
  end if;
end
$g$;

-- lease_billing_anchor has the same one-hop reasoning and the same hole, so it
-- reuses the helper rather than repeating the subquery.
create or replace function public.lease_billing_anchor(
  p_lease_id uuid, p_start_date date, p_renewed_from uuid
)
returns date
language sql
stable
set search_path = public, pg_temp
as $$
  select greatest(
           coalesce(
             (select min(rd.period_start) from public.rent_dues rd
               where rd.lease_id = p_lease_id and rd.kind = 'rent'),
             date_trunc('month', p_start_date)::date
           ),
           public.lease_predecessor_floor(p_lease_id)
         );
$$;


-- -----------------------------------------------------------------------------
-- 6. The three body-level current_date calls the IST sweep missed.
--
-- 20260808000500 rewrote every function whose ARGUMENT DEFAULT was current_date
-- and asserted, per function, that current_date appeared exactly once — which
-- was true of all seven it looked at. It never asked which functions use
-- current_date in their BODY and take no p_as_of at all. Three do, and one of
-- them is get_tenant_statement, whose "As at" line the previous migration's own
-- comment claims to fix. A statement handed to a tenant at 01:00 IST is dated
-- yesterday.
-- -----------------------------------------------------------------------------
do $ist2$
declare
  r     record;
  v_new text;
  v_n   int := 0;
begin
  for r in
    select p.oid, p.proname, pg_get_functiondef(p.oid) as def
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prokind = 'f'
       and pg_get_functiondef(p.oid) ilike '%current_date%'
  loop
    v_new := regexp_replace(r.def, '\mcurrent_date\M',
                            '(now() at time zone ''Asia/Kolkata'')::date', 'gi');
    if v_new = r.def then
      raise exception '%: current_date matched but did not replace', r.proname;
    end if;
    execute v_new;
    v_n := v_n + 1;
    raise notice 'moved % off the UTC calendar day', r.proname;
  end loop;

  if v_n = 0 then
    raise exception 'no function used current_date in its body — expected three';
  end if;
end
$ist2$;


-- -----------------------------------------------------------------------------
-- 7 + 9. renewal_status is pinned, and the guard stops trusting a null auth.uid().
--
-- renewal_status is the column renew_lease checks to decide an agreement has
-- already been renewed, and get_expiring_soon reads it to decide whether to
-- remind anyone. A manager could set it to 'renewed' on a live agreement: the
-- lease vanishes from Coming up, renew_lease then refuses with "This agreement
-- has already been renewed", and there is no screen that puts it back.
--
-- And the guard's first line was `if auth.uid() is null then return new`. That
-- is meant to wave through pg_cron and SECURITY DEFINER jobs, but a
-- service-role JWT also carries no sub, so ANY caller holding the service-role
-- key was exempt from every column rule in this trigger. Not reachable today —
-- the key is server-only and the two server actions that use it do not write
-- leases — but 20260805000200 introduced request_is_end_user() for exactly this
-- distinction, and the guard should not be one route handler away from mattering.
-- -----------------------------------------------------------------------------
create or replace function public.enforce_lease_update_column_scope()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app_role := public.current_app_role();
begin
  -- Not an end user at all: pg_cron, seed scripts, SECURITY DEFINER jobs. Asked
  -- of the REQUEST ROLE rather than of auth.uid(), because a service-role JWT
  -- has no sub either and must not inherit a database job's exemption.
  if not public.request_is_end_user() then
    return new;
  end if;

  if auth.uid() is null then
    raise exception 'Not authorized to change a lease' using errcode = '42501';
  end if;

  if v_role = 'owner_admin' then
    return new;
  end if;

  if v_role = 'property_manager' then
    if tg_op = 'INSERT' then
      if new.renewed_from_lease_id is not null
         and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
      then
        raise exception
          'Renewal history cannot be set by hand. Use Renew on the agreement it follows'
          using errcode = '42501';
      end if;
      /*
       * Only 'renewed' is forbidden at INSERT, and only outside renew_lease.
       *
       * My first draft compared against 'pending', which is not a value this
       * enum has — the labels are not_started, in_discussion, renewed,
       * not_renewing, terminated. It installed cleanly, because plpgsql resolves
       * the cast on first execution, and then every manager lease insert in the
       * suite died on `invalid input value for enum renewal_status: "pending"`.
       * The same shape of latent error as BUG-018 two sections up, made twice in
       * one file.
       *
       * Narrow to 'renewed' deliberately: in_discussion and not_renewing are
       * ordinary things a manager records about a live agreement, and blocking
       * them would be an outage dressed as a guard. What must not be settable by
       * hand is the value renew_lease checks and get_expiring_soon reads.
       */
      if new.renewal_status = 'renewed'::renewal_status
         and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
      then
        raise exception
          'Whether an agreement has been renewed is set by renewing it, not by hand'
          using errcode = '42501';
      end if;
      return new;
    end if;

    if new.id is distinct from old.id
       or new.created_at is distinct from old.created_at
    then
      raise exception 'A lease record cannot be re-identified'
        using errcode = '42501';
    end if;

    if new.unit_id is distinct from old.unit_id
       or new.tenant_id is distinct from old.tenant_id
    then
      raise exception
        'A lease cannot be moved to a different unit or tenant. End this lease and create a new one instead'
        using errcode = '42501';
    end if;

    if new.renewed_from_lease_id is distinct from old.renewed_from_lease_id then
      raise exception
        'Renewal history cannot be edited. Use Renew on the agreement it follows'
        using errcode = '42501';
    end if;

    -- Moving TO 'renewed' by hand, which renew_lease does for itself inside
    -- app.lease_renewal. Every other transition stays a manager's to record.
    if new.renewal_status = 'renewed'::renewal_status
       and old.renewal_status is distinct from 'renewed'::renewal_status
       and coalesce(current_setting('app.lease_renewal', true), '') <> '1'
    then
      raise exception
        'Whether an agreement has been renewed is set by renewing it, not by hand'
        using errcode = '42501';
    end if;

    return new;
  end if;

  raise exception 'Not authorized to change a lease' using errcode = '42501';
end;
$$;


-- -----------------------------------------------------------------------------
-- 10. An expected payment date cannot be years away.
--
-- The column had no upper bound, and the form's date input has no max. One
-- mistyped year — 2027 for 2026, a single keystroke — and the tenant leaves the
-- follow-up list until that date arrives, because get_follow_up_today filters on
-- expected_payment_date <= p_as_of and the nightly resolve only touches dates
-- that have already passed. There is no screen that lists a future expected
-- date, and no way in the app to clear one.
--
-- Two years, not one: an expected payment date is a promise about when money
-- arrives, and the longest honest one this business makes is bounded by the
-- agreement, not by the calendar. Anything beyond that is a typo.
-- -----------------------------------------------------------------------------
do $bound$
declare
  v_n bigint;
begin
  select count(*) into v_n from public.leases
   where expected_payment_date > ((now() at time zone 'Asia/Kolkata')::date + interval '2 years');

  if v_n > 0 then
    -- Recorded, not just announced. The first draft cleared these with only a
    -- raise notice, which on a `supabase db push` is one line among several
    -- hundred: a long commercial agreement with a genuine far-future promise
    -- would have lost it silently, with no way to find out what it had been.
    create table if not exists public.expected_date_horizon_cleared (
      lease_id              uuid primary key,
      previous_expected_date date not null,
      cleared_at            timestamptz not null default now()
    );
    insert into public.expected_date_horizon_cleared (lease_id, previous_expected_date)
    select id, expected_payment_date from public.leases
     where expected_payment_date > ((now() at time zone 'Asia/Kolkata')::date + interval '2 years')
    on conflict (lease_id) do nothing;

    raise warning
      'cleared % expected payment date(s) more than two years out; the previous values are in public.expected_date_horizon_cleared',
      v_n;

    update public.leases set expected_payment_date = null
     where expected_payment_date > ((now() at time zone 'Asia/Kolkata')::date + interval '2 years');
  end if;
end
$bound$;

alter table public.leases drop constraint if exists leases_expected_date_horizon_chk;
alter table public.leases add constraint leases_expected_date_horizon_chk
  check (
    expected_payment_date is null
    or expected_payment_date <= ((now() at time zone 'Asia/Kolkata')::date + interval '2 years')
  ) not valid;
-- NOT VALID deliberately: the check calls now(), so it is not immutable and a
-- full validation would judge historical rows against today's clock. New and
-- updated rows are checked, which is where the typo happens.


-- -----------------------------------------------------------------------------
-- renew_lease has to announce itself BEFORE it touches the outgoing agreement.
--
-- 20260808000500 put `set_config('app.lease_renewal', ...)` immediately before
-- the INSERT of the new lease, because at that point the only guarded column was
-- renewed_from_lease_id, which only the INSERT writes. Pinning renewal_status
-- above moves the goalposts: renew_lease sets renewal_status = 'renewed' on the
-- OLD agreement in an UPDATE that runs well before that line, so a manager's own
-- renewal now refuses itself.
--
-- Caught by 07_hardening_test, which asserts a genuine renewal still works — the
-- control I wrote in the previous round for exactly this class of mistake, doing
-- its job one round later.
--
-- The flag moves to the top of the function, after the two refusals that decide
-- whether a renewal is happening at all. Transaction-local, so it is gone on
-- commit or rollback either way.
-- -----------------------------------------------------------------------------
do $renew2$
declare
  v_old text;
  v_new text;
begin
  select pg_get_functiondef(p.oid) into v_old
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'renew_lease';

  -- Remove the late one, then place it before the first write.
  v_new := replace(v_old, E'  perform set_config(''app.lease_renewal'', ''1'', true);\n\n', '');

  if position(E'  v_early := old_lease.end_date is not null' in v_new) = 0 then
    raise exception 'renew_lease: expected anchor not found — refusing to leave renewals broken';
  end if;

  v_new := replace(
    v_new,
    E'  v_early := old_lease.end_date is not null',
    E'  perform set_config(''app.lease_renewal'', ''1'', true);\n\n'
    || E'  v_early := old_lease.end_date is not null'
  );

  if v_new = v_old then
    raise exception 'renew_lease: nothing changed';
  end if;
  execute v_new;
end
$renew2$;
