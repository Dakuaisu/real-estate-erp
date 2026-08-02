-- =============================================================================
-- Stop new functions from arriving open.
--
-- 20260802000200 revoked EXECUTE from PUBLIC across the schema and granted back
-- a named list. That fixed the functions that existed when it ran, and it fixes
-- nothing about the next one: PostgreSQL grants EXECUTE to PUBLIC on every new
-- function, so the very next migration reopens the hole until somebody sweeps
-- again. 02_rls_test.sql catches that before a release, which is not the same as
-- a production database being safe between two migrations.
--
-- ---------------------------------------------------------------------------
-- The obvious way to write this does nothing at all.
-- ---------------------------------------------------------------------------
-- The natural statement, and the one that reads correctly to anybody reviewing
-- the diff, is:
--
--     alter default privileges in schema public revoke execute on functions from public;
--
-- It succeeds. It has no effect. Measured on this schema:
--
--     -- with IN SCHEMA public
--     pg_default_acl                             -> 0 rows
--     acl on a function created afterwards       -> null (built-in default)
--     anon can execute it                        -> true
--
--     -- without IN SCHEMA
--     pg_default_acl                             -> postgres | - | f | {postgres=X/postgres}
--     acl on a function created afterwards       -> {postgres=X/postgres}
--     anon can execute it                        -> false
--
-- The built-in PUBLIC EXECUTE grant is not a schema-scoped default, so there is
-- nothing schema-scoped to revoke. And it cannot be expressed the long way round
-- either: granting to PUBLIC in the schema and then revoking it deletes the row
-- again, because an empty default ACL is not stored, and an absent row means the
-- built-in default. Verified both ways before writing this.
--
-- So the only form that works is the unqualified one, which applies to every
-- schema this role creates functions in. That is the cost and it is worth
-- naming: an extension installed as this role after today would come out without
-- PUBLIC EXECUTE and would need an explicit grant. pgcrypto, the only one here,
-- is created in 20260730000100, long before this runs.
--
-- This is per-database and per-creating-role. A function created by some other
-- role — Supabase's own platform migrations, in their own schemas — is
-- unaffected, which is why the sweep test in 02_rls_test.sql stays as the
-- backstop rather than being retired in favour of this.
-- =============================================================================

alter default privileges revoke execute on functions from public;

-- Belt and braces for anything created between the 2 August sweep and this
-- statement. Everything in that window already had its grants written by hand,
-- so this should be a no-op — but "should be" is what the sweep exists to check.
do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as signature
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and has_function_privilege('public', p.oid, 'execute')
  loop
    raise notice 'still public-executable, revoking: %', fn.signature;
    execute format('revoke all on function %s from public', fn.signature);
  end loop;
end;
$$;
