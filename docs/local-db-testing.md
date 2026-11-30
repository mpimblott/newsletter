# Database tests without Docker

`npm run db:test` applies every migration to a throwaway Postgres 17 inside the
dev container and runs the pgTAP suites in `supabase/tests/database/`. It needs
no containers, so it's the fast inner loop for schema and RLS work.

```sh
npm run db:test            # all suites
npm run db:test -- 02_sch  # suites whose filename contains "02_sch"
npm run db:stop            # stop the background Postgres
```

Data lives in `.local/pgdata` (git-ignored); the database is recreated on every run.

## How it works

`scripts/db/supabase-stubs.sql` recreates just enough of Supabase for the
migrations to apply: the `anon` / `authenticated` / `service_role` roles and
their default grants, `auth.users` with `auth.uid()` / `auth.role()` /
`auth.jwt()` (reading the same `request.jwt.claims` setting PostgREST sets), and
`storage.buckets` / `storage.objects` with RLS.

Tests impersonate users exactly the way PostgREST does: set the JWT claims, then
`SET ROLE authenticated`. So RLS, column grants and `SECURITY DEFINER`
functions behave as they would for real API requests.

**Limits:** the stubs aren't the real Auth or Storage services. The same test
files run unchanged on the real stack with `npx supabase db test` (see
[host-supabase.md](host-supabase.md)); run them there before relying on a change.

## Setup (one-time, already done in this container)

```sh
brew install postgresql@17 gpatch
git clone --depth 1 --branch v1.3.3 https://github.com/theory/pgtap.git /tmp/pgtap
make -C /tmp/pgtap PG_CONFIG="$(brew --prefix postgresql@17)/bin/pg_config"
make -C /tmp/pgtap install PG_CONFIG="$(brew --prefix postgresql@17)/bin/pg_config"
```

pgTAP is installed into the Homebrew Postgres keg, so **re-run the pgTAP steps
after `brew upgrade postgresql@17`**. The test script tells you if it's missing.

## Writing tests

- One `begin; … rollback;` transaction per file, starting with
  `create extension if not exists pgtap with schema extensions;` and `select plan(n);`.
- Copy the `pg_temp.login(uuid)` / `pg_temp.logout()` / `pg_temp.affected(sql)`
  helpers from an existing suite. `affected()` returns the row count of an
  UPDATE or DELETE, which is how "RLS silently matched 0 rows" is asserted.
  Postgres doesn't allow a data-modifying CTE inside an expression, so this helper is needed.
- Assert denial by error code: `42501` = no privilege or RLS violation,
  `P0001` = our own `raise exception`, `22023` = invalid value, `23505` = unique violation.
