#!/usr/bin/env bash
# Apply all migrations to a throwaway local Postgres (with Supabase stubs) and run
# the pgTAP tests in supabase/tests/database. No Docker required.
#
#   npm run db:test            # run everything
#   npm run db:test -- 01_rls  # only test files whose name contains "01_rls"
#   npm run db:stop            # stop the local Postgres
#
# Requirements: Postgres 17 binaries (brew install postgresql@17) and pgTAP
# installed into that Postgres (see docs/local-db-testing.md).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PG_BIN="${PG_BIN:-$(brew --prefix postgresql@17 2>/dev/null)/bin}"
DATA="$ROOT/.local/pgdata"
SOCK="$ROOT/.local"
PORT="${DB_TEST_PORT:-54399}"
DB="newsletter_test"
FILTER="${1:-}"

export PGHOST="$SOCK" PGPORT="$PORT" PGUSER=postgres
PSQL=("$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -d "$DB")

if [[ "$FILTER" == "--stop" ]]; then
  "$PG_BIN/pg_ctl" -D "$DATA" stop -m fast 2>/dev/null || true
  exit 0
fi

if [[ ! -x "$PG_BIN/postgres" ]]; then
  echo "Postgres binaries not found at $PG_BIN (set PG_BIN)" >&2; exit 1
fi
if [[ ! -f "$("$PG_BIN/pg_config" --sharedir)/extension/pgtap.control" ]]; then
  echo "pgTAP is not installed into $PG_BIN — see docs/local-db-testing.md" >&2; exit 1
fi

mkdir -p "$ROOT/.local"
if [[ ! -f "$DATA/PG_VERSION" ]]; then
  "$PG_BIN/initdb" -D "$DATA" -U postgres --auth=trust -E UTF8 --locale=C >/dev/null
fi
if ! "$PG_BIN/pg_ctl" -D "$DATA" status >/dev/null 2>&1; then
  "$PG_BIN/pg_ctl" -D "$DATA" -l "$DATA/server.log" -w \
    -o "-p $PORT -k $SOCK -c listen_addresses=''" start >/dev/null
fi

"$PG_BIN/dropdb" --if-exists "$DB"
"$PG_BIN/createdb" "$DB"

echo "› applying stubs + migrations"
"${PSQL[@]}" -f "$ROOT/scripts/db/supabase-stubs.sql" >/dev/null
for m in "$ROOT"/supabase/migrations/*.sql; do
  echo "  $(basename "$m")"
  "${PSQL[@]}" -f "$m" >/dev/null
done
"${PSQL[@]}" -c "create extension if not exists pgtap with schema extensions" >/dev/null

failed=0
shopt -s nullglob
for t in "$ROOT"/supabase/tests/database/*.sql; do
  [[ -n "$FILTER" && "$(basename "$t")" != *"$FILTER"* ]] && continue
  echo "› $(basename "$t")"
  if ! out="$("${PSQL[@]}" -t -A -f "$t" 2>&1)"; then
    echo "$out" | sed 's/^/    /'
    failed=1
    continue
  fi
  echo "$out" | grep -E '^(not ok|#)' | sed 's/^/    /' || true
  if echo "$out" | grep -qE '^not ok|Looks like'; then
    failed=1
  else
    echo "    $(echo "$out" | grep -c '^ok') passed"
  fi
done

if [[ $failed -ne 0 ]]; then
  echo "✗ database tests failed"; exit 1
fi
echo "✓ all database tests passed"
