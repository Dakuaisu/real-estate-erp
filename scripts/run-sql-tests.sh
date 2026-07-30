#!/usr/bin/env bash
# =============================================================================
# Runs the SQL test suite against a throwaway local Postgres cluster.
#
#   ./scripts/run-sql-tests.sh
#
# It spins up its own cluster in a temp directory, applies the local shim (which
# stands in for Supabase's auth schema and request roles), applies every
# migration in supabase/migrations in order, then runs every test file. Exits
# non-zero on the first failing assertion.
#
# To run the same tests against a real Supabase project instead, skip the shim:
#   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/01_fifo_allocation_test.sql
#   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/02_rls_test.sql
# (Both wrap themselves in a transaction and roll back, so they leave no data —
# but prefer a staging project over production anyway.)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-/usr/lib/postgresql/16/bin}"

# initdb and the server refuse to run as root.
if [ "$(id -u)" = "0" ]; then
  RUNAS="${SQLTEST_USER:-pgtest}"
  if ! id "$RUNAS" >/dev/null 2>&1; then
    useradd -m "$RUNAS" >/dev/null 2>&1 || true
  fi
  WORKDIR="$(mktemp -d /tmp/sqltest.XXXXXX)"
  cp -r "$REPO_ROOT/supabase" "$WORKDIR/"
  chown -R "$RUNAS" "$WORKDIR"
  exec su "$RUNAS" -s /bin/bash -c "PGBIN='$PGBIN' SQLTEST_ROOT='$WORKDIR' bash '${BASH_SOURCE[0]}'"
fi

SQL_ROOT="${SQLTEST_ROOT:-$REPO_ROOT}"
PGDATA="$(mktemp -d /tmp/pgdata.XXXXXX)"
SOCKDIR="$(mktemp -d /tmp/pgsock.XXXXXX)"
LOGFILE="$PGDATA/server.log"

cleanup() {
  "$PGBIN/pg_ctl" -D "$PGDATA" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$PGDATA" "$SOCKDIR"
}
trap cleanup EXIT

echo "==> initdb"
"$PGBIN/initdb" -D "$PGDATA" -U postgres --auth=trust >/dev/null

echo "==> starting postgres"
"$PGBIN/pg_ctl" -D "$PGDATA" -l "$LOGFILE" \
  -o "-k $SOCKDIR -h '' -c fsync=off -c full_page_writes=off" \
  -w start >/dev/null

export PGHOST="$SOCKDIR"
export PGUSER=postgres
PSQL=("$PGBIN/psql" -X -q -v ON_ERROR_STOP=1 -d erp_test)

"$PGBIN/createdb" -h "$SOCKDIR" -U postgres erp_test

echo "==> applying local Supabase shim"
"${PSQL[@]}" -f "$SQL_ROOT/supabase/tests/00_local_shim.sql" >/dev/null

echo "==> applying migrations"
for f in "$SQL_ROOT"/supabase/migrations/*.sql; do
  echo "    $(basename "$f")"
  # Quieten the "... does not exist, skipping" notices from the idempotent
  # DROP IF EXISTS guards; real problems still surface as warnings or errors.
  PGOPTIONS='-c client_min_messages=warning' "${PSQL[@]}" -f "$f" >/dev/null
done

echo "==> applying test helpers"
PGOPTIONS='-c client_min_messages=warning' "${PSQL[@]}" -f "$SQL_ROOT/supabase/tests/00_test_helpers.sql" >/dev/null

status=0
for f in "$SQL_ROOT"/supabase/tests/*_test.sql; do
  echo ""
  echo "==> $(basename "$f")"
  if ! "${PSQL[@]}" -f "$f"; then
    status=1
    echo "!!! FAILED: $(basename "$f")"
    break
  fi
done

if [ "$status" = "0" ]; then
  echo ""
  echo "==> all SQL tests passed"
fi
exit "$status"
