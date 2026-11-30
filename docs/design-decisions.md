# Design Decisions

The design decisions made for the newsletter app, and the reasons behind them.
Most were decided on 2026-11-29. Items marked *(proposed)* are the current
direction but haven't been confirmed yet.

## 1. Product overview

The app hosts small, invite-only newsletters for groups of friends:

- Invited users submit entries through the site.
- Issues are published on a configurable schedule. Presets are weekly,
  fortnightly and monthly, each with a day, time and timezone.
- Published issues are archived.
- Groups have invites and admin roles. Admins edit publish settings.
- Reminder emails and newsletter emails are sent.
- Entries support image uploads and Markdown.
- Admins choose a theme for their group.

## 2. Product rules

### Access

- The site is **invite-only**, and public sign-up is disabled.
- Only users with `profiles.can_create_groups` can create groups. The platform
  owner sets this flag directly through SQL or the Supabase dashboard. There is
  deliberately no super-admin UI.

### Entries

- **One entry per person per issue.**
- Entries can be saved as **drafts**. Only submitted entries are included in an
  issue or visible to anyone else.
- Other members can't see an entry until its issue is published. **Group admins
  can always see every entry** in their group.
- Authors can always edit their own entries, including after the issue is
  published. Admins can edit any entry in their group.
- **Late entries** can be added to an issue that's already published:
  - in an auto-mode issue, they're visible immediately;
  - in a manual-mode issue, they wait for an admin to approve them.

### Publishing

- Each group has a publish mode, **auto** or **manual**. In manual mode an admin
  has to click Publish. The group's mode is the default, and it is copied onto
  each issue when the issue is created, so later changes to the group don't
  affect existing issues.
- Admins can move the publish date of an individual issue.
- **Empty issues are skipped.** The date moves to the next preset slot.

All of these rules are enforced in the database schema and RLS policies, not
only in the UI.

## 3. Backend: Supabase Cloud

**Decision:** Supabase Cloud (Postgres, Auth, Storage, Edge Functions, Cron).

**Alternatives considered:** Appwrite, Firebase, and PocketBase self-hosted on
the owner's home server.

**Why:**
- The goal is to manage as little security ourselves as possible. Postgres
  Row-Level Security and Storage policies cover authorization in one place.
- Self-hosting Supabase was judged too heavy to run.
- PocketBase was the best self-hosted option, but it isn't API-compatible with
  Supabase, so switching later would mean porting the app.

**Caveats:**
- The free tier pauses a project after about a week of inactivity. Either run
  an external keep-alive write (from the home server or GitHub Actions) or
  upgrade to Pro (about $25/month).
- The home server is available for auxiliary cron jobs and workers if needed.

## 4. Architecture

**Decision: "Architecture A", with no application server.**

- A static **React (Vite) SPA** that uses only the Supabase **anon key**.
- **All authorization lives in RLS.** The client is treated as untrusted.
- Privileged operations (sending invites, sending email, publishing issues) run
  in **Supabase Edge Functions** (Deno).
- No Next.js or SSR, and the service-role key is never used in app code.

**Why:** it has the fewest moving parts and the smallest amount of security
code we have to maintain ourselves.

### Scheduling *(proposed)*

A single Supabase Cron job runs every 15–60 minutes and calls an Edge Function.
That function publishes every group whose `next_publish_at` has passed.

### Hosting *(proposed)*

Cloudflare Pages for the static SPA.

## 5. UI and theming

- **Tailwind CSS + shadcn/ui.**
- Admins theme their group by picking from presets and setting design tokens,
  which are applied as CSS variables. Arbitrary custom CSS isn't allowed.

## 6. Content

### Markdown

- Entries are stored as raw Markdown.
- They're rendered with remark/rehype and passed through **rehype-sanitize**.
  Because we render user-written content, preventing XSS is our job.

### Images

- Images are stored in a **private Storage bucket**. The site displays them
  through signed URLs.
- Emails **don't embed images**. They link to the issue on the site instead, so
  images never need to be public.

## 7. Email *(proposed)*

**Resend + React Email** for reminders and newsletters. Resend also acts as the
custom SMTP provider for Supabase Auth emails such as invites.

## 8. Development environment

Development happens inside a rootless Podman container that has no root access,
no Docker or Podman socket and no `/dev/fuse`. Mounting the host Podman socket
was considered and rejected so that the sandbox stays as strict as it is.

- **Schema and RLS tests:** run `npm run db:test`. This uses Homebrew
  `postgresql@17` with pgTAP built from source into that keg, and
  `scripts/db/supabase-stubs.sql` to fake the Supabase roles, `auth` and
  `storage`. After a Postgres upgrade through Homebrew, pgTAP has to be
  installed again. See [local-db-testing.md](local-db-testing.md).
- **Full stack:** the developer runs `supabase start` **on the host**, and the
  container reaches it at `host.containers.internal` (or through
  `--network=host`). See [host-supabase.md](host-supabase.md).

## Next steps

- Design the data model and RLS policies so they enforce the rules in section 2.
- Confirm the proposed choices: hosting, email provider and cron cadence.
