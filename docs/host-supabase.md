# Running the full Supabase stack from the host

The dev container has no Docker/Podman of its own, so `supabase start` runs on
the **host** and the container talks to it over the network. Use this when you
need the real stack: Auth (magic links), Storage API, Edge Functions, Studio,
and the local mail catcher. Schema and RLS work doesn't need it — that runs in
the container with `npm run db:test` (see [local-db-testing.md](local-db-testing.md)).

```
┌──────────────── host ────────────────┐
│  podman ── supabase start            │
│    API      :54321   Studio  :54323  │
│    Postgres :54322   Mail    :54324  │
│        ▲                             │
│        │ host.containers.internal    │
│  ┌─────┴──── dev container ───────┐  │
│  │ vite :5173, psql, tests        │  │
│  └────────────────────────────────┘  │
└──────────────────────────────────────┘
```

## 1. One-time host setup

1. **Find the project on the host.** The repo is bind-mounted into the container;
   run the CLI from the same folder on the host so it picks up `supabase/config.jsonc`
   and `supabase/migrations`:

   ```sh
   podman inspect <container-name> \
     --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{println}}{{end}}'
   ```

2. **Enable the Podman API socket** (the Supabase CLI speaks the Docker API):

   ```sh
   systemctl --user enable --now podman.socket
   export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/podman/podman.sock"   # add to ~/.bashrc
   ```

3. **Install Node** on the host if it isn't there. The CLI is a dev dependency of
   the project, so `npx supabase …` uses the pinned version. (Alternatively
   `brew install supabase/tap/supabase`.)

## 2. Start the stack (host)

```sh
cd /path/to/newsletter        # host path from step 1
npm install                   # if node_modules isn't already shared via the mount
npx supabase start            # first run pulls ~12 images; takes a few minutes
npx supabase status           # prints URLs and keys
```

`supabase start` applies `supabase/migrations/*` and `supabase/seed.sql`.
Log analytics is disabled in `config.jsonc` because its collector wants a Docker
socket and tends to fail under Podman.

**If start fails under Podman:**
- Permission errors on bind mounts with SELinux (Fedora): run the dev container
  and host with matching labels, or try `npx supabase start --ignore-health-check`
  to see which service is unhealthy, then `podman logs <container>`.
- `Cannot connect to the Docker daemon`: `DOCKER_HOST` isn't exported in that shell.
- To trim the stack while debugging: `npx supabase start -x realtime,studio`.

## 3. Reach the stack from the container

Inside the dev container the host is `host.containers.internal`. Check it:

```sh
curl -s http://host.containers.internal:54321/auth/v1/health
```

If that **fails**, the host's Supabase ports are probably only listening on the
host's loopback, which a rootless container can't reach by default. Pick one:

- **Simplest:** recreate the dev container with `--network=host`. Then use
  `http://127.0.0.1:54321` everywhere, in the container and in your browser.
- **Keep the default pasta network:** pasta can map an address to the host's
  loopback with its `--map-host-loopback` option (`man pasta`; it's passed
  through Podman as `--network=pasta:<options>`). Then use that address in place
  of `host.containers.internal`. Check `podman info` and `man pasta` for what
  your version supports.

Either way, don't make the local stack listen on your LAN: the local keys are
well-known demo keys.

## 4. Point the app at it (container)

```sh
cp .env.example .env.local
# fill VITE_SUPABASE_URL / VITE_SUPABASE_ANON_KEY from `npx supabase status` on the host,
# using the host address that worked in step 3
npm run dev -- --host 0.0.0.0
```

The Auth redirect allow-list in `config.jsonc` is `http://127.0.0.1:5173` /
`http://localhost:5173`. If you open the app on another URL, add it to
`auth.additional_redirect_urls` and restart the stack.

## 5. Create your account

Public sign-up is off (invite-only), so create yourself directly:

1. Open Studio at `http://127.0.0.1:54323` → **Authentication → Add user**
   (works with sign-up disabled). Use any email — nothing leaves your machine.
2. In Studio's SQL editor, grant yourself group creation:

   ```sql
   update public.profiles set can_create_groups = true
   where id = (select id from auth.users where email = 'you@example.com');
   ```

3. Sign in with a magic link from the app; read the email in the mail catcher
   at `http://127.0.0.1:54324`.

`npx supabase db reset` wipes the database, so you'll repeat this after a reset.

## 6. Day-to-day commands (host)

| Task | Command |
|---|---|
| Re-apply all migrations + seed | `npx supabase db reset` |
| Run pgTAP tests on the real stack | `npx supabase db test` |
| New migration | `npx supabase migration new <name>` (or create it from the container — it's the same folder) |
| Regenerate TS types | `npx supabase gen types typescript --local > src/lib/database.types.ts` |
| Serve Edge Functions with live reload | `npx supabase functions serve` |
| Stop (keeps data) | `npx supabase stop` |
| Stop and delete data | `npx supabase stop --no-backup` |

From the container you can also use the database directly:

```sh
psql "postgresql://postgres:postgres@host.containers.internal:54322/postgres"
```

## Alternative: drive host Podman from the container

Mounting the host socket into the dev container
(`-v $XDG_RUNTIME_DIR/podman/podman.sock:/run/podman.sock` and
`DOCKER_HOST=unix:///run/podman.sock`) lets `npx supabase start` run from inside
the container. It's convenient but gives the container control over all your
host user's containers, and the project must be mounted at the **same absolute
path** on host and container because the CLI's bind mounts resolve on the host.
We chose not to do this by default.
