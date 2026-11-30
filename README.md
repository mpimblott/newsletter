# Newsletter

An invite-only newsletter for groups of friends. Members write one entry per
issue (in Markdown, with images). Issues publish on a schedule and are kept in
an archive. Reminder and "new issue" emails link back to the site.

## Stack

| Layer | Choice |
|---|---|
| Frontend | React + Vite SPA, Tailwind CSS v4, shadcn/ui |
| Backend | Supabase: Postgres with RLS, Auth, Storage, Cron, Edge Functions |
| Email | Resend + React Email *(planned)* |
| Hosting | Cloudflare Pages + Supabase Cloud *(planned)* |

The browser only holds the public anon key. **Authorization lives in the
database:** row-level security, column-level grants, and a few `SECURITY DEFINER`
functions for privileged workflows. Read the header of
`supabase/migrations/*_core_schema.sql` for the model.

## Layout

```
src/                      React app
supabase/
  config.jsonc            local stack config (sign-up disabled: invite-only)
  migrations/             schema, RLS, storage policies, publishing logic
  tests/database/         pgTAP suites (RLS, scheduling, storage)
  seed.sql
scripts/db/               Docker-free test runner + Supabase stubs
docs/
  host-supabase.md        running `supabase start` on the host
  local-db-testing.md     how the in-container DB tests work
```

## Commands

```sh
npm run dev        # Vite dev server (needs .env.local, see .env.example)
npm run build      # type-check + production build
npm run db:test    # apply migrations to a local Postgres and run pgTAP
npm run db:stop    # stop that Postgres
```

To run the full Supabase stack, see [docs/host-supabase.md](docs/host-supabase.md).

## Product rules (encoded in the schema)

- Invite-only. Only users with `profiles.can_create_groups` (set by the platform
  owner) can create groups. The creator becomes owner.
- Roles: owner, admin, member. Admins edit settings, invite, reschedule
  issues, approve late entries, and see and edit every entry.
- One entry per person per issue, as a draft or submitted. Other members see
  entries only after publication. Authors can always edit their own.
- Publishing modes, set per group and copied onto each issue: **auto**, or **manual**
  (an admin publishes). Empty issues are skipped to the next slot. Admins can
  move an individual issue's date.
- Late entries on a published issue appear at once on auto issues and wait
  for admin approval on manual ones.
