-- =============================================================================
-- Core schema: profiles, groups, memberships, invites, issues, entries, images,
-- email log, plus RLS, column privileges, storage policies and publishing logic.
--
-- Security model in one paragraph:
--   * The browser holds only the anon key and acts as `authenticated` once
--     signed in. Every table has RLS enabled; `anon` gets no privileges at all.
--   * Column-level GRANTs restrict *which* columns a client may write (RLS can
--     only restrict *which rows*). Anything not granted is set by triggers or by
--     SECURITY DEFINER functions.
--   * Policy helpers live in the `private` schema, which PostgREST does not
--     expose, so they can't be called as RPCs.
--   * Privileged workflows (publishing, approvals, invites) go through
--     SECURITY DEFINER functions that check the caller's role explicitly.
-- =============================================================================

create schema if not exists private;
grant usage on schema private to authenticated, service_role;

-- -----------------------------------------------------------------------------
-- Types
-- -----------------------------------------------------------------------------
create type public.group_role as enum ('owner', 'admin', 'member');
create type public.publish_interval as enum ('weekly', 'fortnightly', 'monthly');
create type public.publish_mode as enum ('auto', 'manual');
create type public.issue_status as enum ('open', 'awaiting_publish', 'published');
create type public.entry_status as enum ('draft', 'submitted');
create type public.entry_approval as enum ('approved', 'pending');

-- -----------------------------------------------------------------------------
-- Tables
-- -----------------------------------------------------------------------------
create table public.profiles (
  id                uuid primary key references auth.users (id) on delete cascade,
  display_name      text not null default '' check (char_length(display_name) <= 80),
  avatar_path       text,
  -- Platform-level flag. Only the platform owner sets this (dashboard / SQL).
  can_create_groups boolean not null default false,
  created_at        timestamptz not null default now()
);

create table public.groups (
  id                     uuid primary key default gen_random_uuid(),
  name                   text not null check (char_length(name) between 1 and 100),
  slug                   text not null unique
                           check (char_length(slug) <= 50 and slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  created_by             uuid not null default auth.uid() references public.profiles (id),
  publish_interval       public.publish_interval not null default 'weekly',
  publish_weekday        smallint not null default 5 check (publish_weekday between 0 and 6), -- 0 = Sunday
  publish_day_of_month   smallint not null default 1 check (publish_day_of_month between 1 and 28),
  publish_time           time not null default '09:00',
  timezone               text not null default 'UTC',
  reminder_offsets_hours integer[] not null default '{72,24}'
                           check (cardinality(reminder_offsets_hours) <= 5
                                  and array_position(reminder_offsets_hours, null) is null
                                  and 0 < all (reminder_offsets_hours)
                                  and 720 >= all (reminder_offsets_hours)),
  publish_mode           public.publish_mode not null default 'auto',
  theme                  jsonb not null default '{"preset": "classic"}'
                           check (jsonb_typeof(theme) = 'object'
                                  and theme - array['preset', 'accent', 'font', 'logo_path'] = '{}'::jsonb
                                  and theme ->> 'preset' in ('classic', 'serif', 'bold', 'pastel')
                                  and (not theme ? 'accent' or theme ->> 'accent' ~ '^#[0-9a-fA-F]{6}$')
                                  and (not theme ? 'font' or theme ->> 'font' in ('sans', 'serif', 'mono'))),
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);

create table public.group_members (
  group_id  uuid not null references public.groups (id) on delete cascade,
  user_id   uuid not null references public.profiles (id) on delete cascade,
  role      public.group_role not null default 'member',
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create unique index group_members_one_owner on public.group_members (group_id) where role = 'owner';
create index group_members_user_id on public.group_members (user_id);

create table public.invites (
  id          uuid primary key default gen_random_uuid(),
  group_id    uuid not null references public.groups (id) on delete cascade,
  email       text not null check (email ~ '^[^@\s]+@[^@\s]+$'),
  role        public.group_role not null default 'member' check (role <> 'owner'),
  -- sha256 hex of the token in the invite link; the raw token is never stored.
  token_hash  text not null unique,
  invited_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '14 days',
  accepted_at timestamptz,
  accepted_by uuid references public.profiles (id) on delete set null
);
create unique index invites_one_pending_per_email
  on public.invites (group_id, lower(email)) where accepted_at is null;

create table public.issues (
  id                      uuid primary key default gen_random_uuid(),
  group_id                uuid not null references public.groups (id) on delete cascade,
  number                  integer not null check (number > 0),
  status                  public.issue_status not null default 'open',
  publish_mode            public.publish_mode not null,
  publishes_at            timestamptz not null,
  -- true once an admin moves the date by hand; schedule changes then leave it alone.
  publishes_at_overridden boolean not null default false,
  opened_at               timestamptz not null default now(),
  published_at            timestamptz,
  published_by            uuid references public.profiles (id) on delete set null,
  unique (group_id, number)
);
-- At most one not-yet-published issue per group.
create unique index issues_one_unpublished_per_group
  on public.issues (group_id) where status <> 'published';
create index issues_due on public.issues (publishes_at) where status <> 'published';

create table public.entries (
  id                   uuid primary key default gen_random_uuid(),
  issue_id             uuid not null references public.issues (id) on delete cascade,
  group_id             uuid not null references public.groups (id) on delete cascade, -- set by trigger
  author_id            uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  title                text not null default '' check (char_length(title) <= 200),
  body_md              text not null default '' check (char_length(body_md) <= 50000),
  status               public.entry_status not null default 'draft',
  approval             public.entry_approval, -- null while draft; set by trigger on submit
  submitted_at         timestamptz,
  edited_after_publish boolean not null default false,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  unique (issue_id, author_id) -- one entry per person per issue
);
create index entries_group_id on public.entries (group_id);
create index entries_author_id on public.entries (author_id);

create table public.entry_images (
  id           uuid primary key default gen_random_uuid(),
  entry_id     uuid not null references public.entries (id) on delete cascade,
  group_id     uuid not null references public.groups (id) on delete cascade, -- set by trigger
  storage_path text not null unique,
  alt          text not null default '' check (char_length(alt) <= 300),
  position     smallint not null default 0,
  created_at   timestamptz not null default now()
);
create index entry_images_entry_id on public.entry_images (entry_id);

-- Written only by the server (Edge Functions with the service role). The unique
-- key makes email sends idempotent: claim the row first, then send.
create table public.email_log (
  id             bigint generated always as identity primary key,
  group_id       uuid not null references public.groups (id) on delete cascade,
  issue_id       uuid references public.issues (id) on delete cascade,
  user_id        uuid not null references public.profiles (id) on delete cascade,
  kind           text not null, -- e.g. 'reminder:24', 'published', 'awaiting_publish', 'late_entry_pending'
  for_publish_at timestamptz,   -- the publish date the email was about (reminders re-send if it moves)
  sent_at        timestamptz not null default now(),
  unique nulls not distinct (issue_id, user_id, kind, for_publish_at)
);

-- -----------------------------------------------------------------------------
-- Policy helpers (private schema; SECURITY DEFINER so they can read membership
-- without recursing through group_members' own RLS)
-- -----------------------------------------------------------------------------
create function private.is_member(p_group_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.group_members
    where group_id = p_group_id and user_id = (select auth.uid())
  );
$$;

create function private.is_admin(p_group_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.group_members
    where group_id = p_group_id and user_id = (select auth.uid()) and role in ('owner', 'admin')
  );
$$;

create function private.is_owner(p_group_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.group_members
    where group_id = p_group_id and user_id = (select auth.uid()) and role = 'owner'
  );
$$;

create function private.can_create_groups() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select can_create_groups from public.profiles where id = (select auth.uid())), false);
$$;

create function private.shares_group_with(p_user_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1
    from public.group_members mine
    join public.group_members theirs on theirs.group_id = mine.group_id
    where mine.user_id = (select auth.uid()) and theirs.user_id = p_user_id
  );
$$;

create function private.issue_is_published(p_issue_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.issues where id = p_issue_id and status = 'published');
$$;

-- Visible to: the author, group admins, and other members once the issue is
-- published and the entry is submitted + approved.
create function private.can_view_entry(p_entry_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.entries e
    where e.id = p_entry_id
      and (
        e.author_id = (select auth.uid())
        or private.is_admin(e.group_id)
        or (private.is_member(e.group_id)
            and e.status = 'submitted' and e.approval = 'approved'
            and private.issue_is_published(e.issue_id))
      )
  );
$$;

create function private.can_edit_entry(p_entry_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.entries e
    where e.id = p_entry_id
      and ((e.author_id = (select auth.uid()) and private.is_member(e.group_id))
           or private.is_admin(e.group_id))
  );
$$;

-- Storage object paths: {group_id}/{issue_id}/{author_id}/{filename}
create function private.can_access_entry_image(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare
  v_parts  text[] := string_to_array(p_name, '/');
  v_uuid   constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_group  uuid;
  v_issue  uuid;
  v_author uuid;
begin
  if cardinality(v_parts) <> 4 or v_parts[4] = ''
     or v_parts[1] !~ v_uuid or v_parts[2] !~ v_uuid or v_parts[3] !~ v_uuid then
    return false;
  end if;
  v_group := v_parts[1]::uuid;
  v_issue := v_parts[2]::uuid;
  v_author := v_parts[3]::uuid;

  if not exists (select 1 from public.issues where id = v_issue and group_id = v_group) then
    return false;
  end if;
  if private.is_admin(v_group) then
    return true;
  end if;
  if v_author = (select auth.uid()) then
    return private.is_member(v_group);
  end if;
  if p_write then
    return false;
  end if;
  -- Reading someone else's image: same rule as reading their entry.
  return private.is_member(v_group) and exists (
    select 1 from public.entries e
    join public.issues i on i.id = e.issue_id
    where e.issue_id = v_issue and e.author_id = v_author
      and e.status = 'submitted' and e.approval = 'approved' and i.status = 'published'
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- Scheduling
-- -----------------------------------------------------------------------------
-- Next preset slot strictly after p_after, in the group's local time.
-- Fortnightly = the weekly slot at least 7 days after p_after (i.e. +14 from a slot).
create function private.next_publish_slot(
  p_interval     public.publish_interval,
  p_weekday      smallint,
  p_day_of_month smallint,
  p_time         time,
  p_tz           text,
  p_after        timestamptz
) returns timestamptz
language plpgsql stable set search_path = '' as $$
declare
  v_after     timestamptz := p_after;
  v_local     timestamp;
  v_date      date;
  v_candidate timestamptz;
begin
  if p_interval = 'fortnightly' then
    v_after := p_after + interval '7 days';
  end if;
  v_local := v_after at time zone p_tz;

  if p_interval = 'monthly' then
    v_date := make_date(extract(year from v_local)::int, extract(month from v_local)::int, p_day_of_month);
    v_candidate := (v_date + p_time) at time zone p_tz;
    if v_candidate <= v_after then
      v_date := (v_date + interval '1 month')::date;
      v_candidate := (v_date + p_time) at time zone p_tz;
    end if;
  else
    v_date := v_local::date + ((p_weekday - extract(dow from v_local)::int + 7) % 7);
    v_candidate := (v_date + p_time) at time zone p_tz;
    if v_candidate <= v_after then
      v_date := v_date + 7;
      v_candidate := (v_date + p_time) at time zone p_tz;
    end if;
  end if;
  return v_candidate;
end;
$$;

create function private.next_slot_for_group(p_group_id uuid, p_after timestamptz) returns timestamptz
language sql stable security definer set search_path = '' as $$
  select private.next_publish_slot(g.publish_interval, g.publish_weekday, g.publish_day_of_month,
                                   g.publish_time, g.timezone, p_after)
  from public.groups g where g.id = p_group_id;
$$;

-- Publishes an issue and opens the next one. Callers must authorize first.
create function private.publish_issue(p_issue_id uuid, p_actor uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_issue public.issues;
  v_next  uuid;
begin
  select * into v_issue from public.issues where id = p_issue_id for update;
  if not found or v_issue.status = 'published' then
    raise exception 'issue % is not publishable', p_issue_id using errcode = 'P0001';
  end if;

  update public.issues
     set status = 'published', published_at = now(), published_by = p_actor
   where id = p_issue_id;

  insert into public.issues (group_id, number, publish_mode, publishes_at)
  select g.id, v_issue.number + 1, g.publish_mode,
         private.next_slot_for_group(g.id, greatest(now(), v_issue.publishes_at))
    from public.groups g where g.id = v_issue.group_id
  returning id into v_next;

  return v_next;
end;
$$;

-- -----------------------------------------------------------------------------
-- Triggers
-- -----------------------------------------------------------------------------
-- Create a profile for every new auth user.
create function private.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''),
                           split_part(coalesce(new.email, ''), '@', 1)));
  return new;
end;
$$;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function private.handle_new_user();

create function private.groups_before_write() returns trigger
language plpgsql set search_path = '' as $$
begin
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = new.timezone) then
    raise exception 'unknown timezone: %', new.timezone using errcode = '22023';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger groups_before_write
  before insert or update on public.groups
  for each row execute function private.groups_before_write();

-- New group: creator becomes owner and the first issue opens.
create function private.groups_after_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.group_members (group_id, user_id, role) values (new.id, new.created_by, 'owner');
  insert into public.issues (group_id, number, publish_mode, publishes_at)
  values (new.id, 1, new.publish_mode, private.next_slot_for_group(new.id, now()));
  return new;
end;
$$;
create trigger groups_after_insert
  after insert on public.groups
  for each row execute function private.groups_after_insert();

-- Schedule / mode changes flow through to the open issue (unless its date was
-- moved by hand).
create function private.groups_after_update() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (new.publish_interval, new.publish_weekday, new.publish_day_of_month, new.publish_time, new.timezone)
     is distinct from
     (old.publish_interval, old.publish_weekday, old.publish_day_of_month, old.publish_time, old.timezone) then
    update public.issues
       set publishes_at = private.next_slot_for_group(new.id, now())
     where group_id = new.id and status = 'open' and not publishes_at_overridden;
  end if;
  if new.publish_mode is distinct from old.publish_mode then
    update public.issues set publish_mode = new.publish_mode
     where group_id = new.id and status = 'open';
  end if;
  return new;
end;
$$;
create trigger groups_after_update
  after update on public.groups
  for each row execute function private.groups_after_update();

-- Membership guard: the owner row is immutable (except via group deletion).
create function private.group_members_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    if old.role = 'owner' and exists (select 1 from public.groups where id = old.group_id) then
      raise exception 'the group owner cannot be removed' using errcode = 'P0001';
    end if;
    return old;
  end if;
  if old.role = 'owner' or new.role = 'owner' then
    raise exception 'ownership cannot be changed here' using errcode = 'P0001';
  end if;
  return new;
end;
$$;
create trigger group_members_guard
  before update or delete on public.group_members
  for each row execute function private.group_members_guard();

-- Admin edits to an issue's date. `current_user = 'authenticated'` distinguishes
-- a client request from system updates made inside SECURITY DEFINER functions.
create function private.issues_before_update() returns trigger
language plpgsql set search_path = '' as $$
begin
  if current_user = 'authenticated' and new.publishes_at is distinct from old.publishes_at then
    -- Checked here rather than in the policy so admins can still change other
    -- columns (e.g. publish_mode) on an issue whose date has already passed.
    if new.publishes_at <= now() then
      raise exception 'publish date must be in the future' using errcode = '22023';
    end if;
    new.publishes_at_overridden := true;
    if old.status = 'awaiting_publish' then
      new.status := 'open'; -- moved back into the future: collect entries until then
    end if;
  end if;
  return new;
end;
$$;
create trigger issues_before_update
  before update on public.issues
  for each row execute function private.issues_before_update();

-- Entries: derive group_id, approval, timestamps.
create function private.entries_before_write() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_issue public.issues;
begin
  select * into v_issue from public.issues where id = new.issue_id;

  if tg_op = 'INSERT' then
    new.group_id := v_issue.group_id;
  else
    new.updated_at := now();
    if v_issue.status = 'published' and old.status = 'submitted'
       and (new.title, new.body_md) is distinct from (old.title, old.body_md) then
      new.edited_after_publish := true;
    end if;
  end if;

  if new.status = 'submitted' and (tg_op = 'INSERT' or old.status = 'draft') then
    new.submitted_at := now();
    -- Before publication: part of the issue. After: auto issues show it at once,
    -- manual issues need an admin to approve it.
    new.approval := case
      when v_issue.status <> 'published' or v_issue.publish_mode = 'auto' then 'approved'
      else 'pending'
    end::public.entry_approval;
  elsif new.status = 'draft' then
    new.submitted_at := null;
    new.approval := null;
  end if;
  return new;
end;
$$;
create trigger entries_before_write
  before insert or update on public.entries
  for each row execute function private.entries_before_write();

-- Images: derive group_id and pin the storage path to the entry's folder.
create function private.entry_images_before_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_entry public.entries;
begin
  select * into v_entry from public.entries where id = new.entry_id;
  new.group_id := v_entry.group_id;
  if new.storage_path not like v_entry.group_id || '/' || v_entry.issue_id || '/' || v_entry.author_id || '/%' then
    raise exception 'storage_path must live under the entry''s folder' using errcode = '22023';
  end if;
  return new;
end;
$$;
create trigger entry_images_before_insert
  before insert on public.entry_images
  for each row execute function private.entry_images_before_insert();

-- -----------------------------------------------------------------------------
-- RPCs (callable via supabase.rpc)
-- -----------------------------------------------------------------------------
create function public.accept_invite(p_token text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_uid    uuid := auth.uid();
  v_email  text;
  v_invite public.invites;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  select email into v_email from auth.users where id = v_uid;

  select * into v_invite from public.invites
   where token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
     and accepted_at is null and expires_at > now()
   for update;
  if not found or lower(v_invite.email) <> lower(coalesce(v_email, '')) then
    raise exception 'invite is invalid, expired, or for a different email address' using errcode = 'P0001';
  end if;

  insert into public.group_members (group_id, user_id, role)
  values (v_invite.group_id, v_uid, v_invite.role)
  on conflict (group_id, user_id) do nothing;
  update public.invites set accepted_at = now(), accepted_by = v_uid where id = v_invite.id;
  return v_invite.group_id;
end;
$$;

-- Admin publishes an issue by hand. Returns the id of the newly opened issue.
-- Emails are sent afterwards by the scheduled `tick` function (outbox pattern).
create function public.publish_issue(p_issue_id uuid) returns uuid
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin((select group_id from public.issues where id = p_issue_id)) then
    raise exception 'only group admins can publish' using errcode = '42501';
  end if;
  return private.publish_issue(p_issue_id, auth.uid());
end;
$$;

create function public.approve_entry(p_entry_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_group uuid;
begin
  select group_id into v_group from public.entries
   where id = p_entry_id and status = 'submitted' and approval = 'pending';
  if v_group is null or not private.is_admin(v_group) then
    raise exception 'entry not found or not permitted' using errcode = '42501';
  end if;
  update public.entries set approval = 'approved' where id = p_entry_id;
end;
$$;

-- Called by the scheduled `tick` Edge Function (service role only).
-- For every due issue: skip if empty, publish if auto, else hand to admins.
create function public.process_due_issues()
returns table (issue_id uuid, group_id uuid, action text)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  r public.issues;
begin
  for r in
    select * from public.issues i
     where i.status in ('open', 'awaiting_publish') and i.publishes_at <= now()
     order by i.publishes_at
     for update skip locked
  loop
    issue_id := r.id;
    group_id := r.group_id;

    if r.status = 'awaiting_publish' then
      -- An admin may have switched a waiting issue to auto.
      if r.publish_mode = 'auto' then
        perform private.publish_issue(r.id, null);
        action := 'published';
        return next;
      end if;
      continue;
    end if;

    if not exists (select 1 from public.entries e where e.issue_id = r.id and e.status = 'submitted') then
      update public.issues i
         set publishes_at = private.next_slot_for_group(r.group_id, greatest(now(), r.publishes_at)),
             publishes_at_overridden = false
       where i.id = r.id;
      action := 'skipped';
    elsif r.publish_mode = 'auto' then
      perform private.publish_issue(r.id, null);
      action := 'published';
    else
      update public.issues i set status = 'awaiting_publish' where i.id = r.id;
      action := 'awaiting_publish';
    end if;
    return next;
  end loop;
end;
$$;

-- -----------------------------------------------------------------------------
-- Row level security
-- -----------------------------------------------------------------------------
alter table public.profiles      enable row level security;
alter table public.groups        enable row level security;
alter table public.group_members enable row level security;
alter table public.invites       enable row level security;
alter table public.issues        enable row level security;
alter table public.entries       enable row level security;
alter table public.entry_images  enable row level security;
alter table public.email_log     enable row level security; -- no policies: server only

-- profiles
create policy "profiles: read self and group-mates" on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or private.shares_group_with(id));
create policy "profiles: update self" on public.profiles
  for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

-- groups
create policy "groups: members read" on public.groups
  for select to authenticated using (private.is_member(id));
create policy "groups: flagged users create" on public.groups
  for insert to authenticated
  with check (private.can_create_groups() and created_by = (select auth.uid()));
create policy "groups: admins update" on public.groups
  for update to authenticated
  using (private.is_admin(id)) with check (private.is_admin(id));
create policy "groups: owner deletes" on public.groups
  for delete to authenticated using (private.is_owner(id));

-- group_members
create policy "members: members read" on public.group_members
  for select to authenticated using (private.is_member(group_id));
create policy "members: admins change roles" on public.group_members
  for update to authenticated
  using (private.is_admin(group_id)) with check (private.is_admin(group_id));
create policy "members: admins remove, members leave" on public.group_members
  for delete to authenticated
  using (private.is_admin(group_id) or user_id = (select auth.uid()));

-- invites (created by the send-invite Edge Function; admins can list/revoke)
create policy "invites: admins read" on public.invites
  for select to authenticated using (private.is_admin(group_id));
create policy "invites: admins revoke" on public.invites
  for delete to authenticated using (private.is_admin(group_id));

-- issues
create policy "issues: members read" on public.issues
  for select to authenticated using (private.is_member(group_id));
create policy "issues: admins reschedule unpublished" on public.issues
  for update to authenticated
  using (private.is_admin(group_id) and status <> 'published')
  with check (private.is_admin(group_id));

-- entries
create policy "entries: author, admins, or members once published" on public.entries
  for select to authenticated
  using (
    author_id = (select auth.uid())
    or private.is_admin(group_id)
    or (private.is_member(group_id)
        and status = 'submitted' and approval = 'approved'
        and private.issue_is_published(issue_id))
  );
create policy "entries: members write their own" on public.entries
  for insert to authenticated
  with check (author_id = (select auth.uid()) and private.is_member(group_id));
create policy "entries: author or admin edits" on public.entries
  for update to authenticated
  using ((author_id = (select auth.uid()) and private.is_member(group_id)) or private.is_admin(group_id))
  with check ((author_id = (select auth.uid()) and private.is_member(group_id)) or private.is_admin(group_id));
create policy "entries: author deletes before publish, admins any time" on public.entries
  for delete to authenticated
  using ((author_id = (select auth.uid()) and not private.issue_is_published(issue_id))
         or private.is_admin(group_id));

-- entry_images
create policy "entry_images: same visibility as entry" on public.entry_images
  for select to authenticated using (private.can_view_entry(entry_id));
create policy "entry_images: entry editors add" on public.entry_images
  for insert to authenticated with check (private.can_edit_entry(entry_id));
create policy "entry_images: entry editors update" on public.entry_images
  for update to authenticated
  using (private.can_edit_entry(entry_id)) with check (private.can_edit_entry(entry_id));
create policy "entry_images: entry editors delete" on public.entry_images
  for delete to authenticated using (private.can_edit_entry(entry_id));

-- -----------------------------------------------------------------------------
-- Privileges. Supabase grants ALL on new public tables to anon/authenticated by
-- default; reset that and grant exactly what the client needs.
-- -----------------------------------------------------------------------------
revoke all on public.profiles, public.groups, public.group_members, public.invites,
              public.issues, public.entries, public.entry_images, public.email_log
  from anon, authenticated;

grant select on public.profiles, public.groups, public.group_members, public.invites,
                public.issues, public.entries, public.entry_images
  to authenticated;

grant update (display_name, avatar_path) on public.profiles to authenticated;

grant insert (name, slug, publish_interval, publish_weekday, publish_day_of_month, publish_time,
              timezone, reminder_offsets_hours, publish_mode, theme)
  on public.groups to authenticated;
grant update (name, slug, publish_interval, publish_weekday, publish_day_of_month, publish_time,
              timezone, reminder_offsets_hours, publish_mode, theme)
  on public.groups to authenticated;
grant delete on public.groups to authenticated;

grant update (role) on public.group_members to authenticated;
grant delete on public.group_members to authenticated;

grant delete on public.invites to authenticated;

grant update (publishes_at, publish_mode) on public.issues to authenticated;

grant insert (issue_id, title, body_md, status) on public.entries to authenticated;
grant update (title, body_md, status) on public.entries to authenticated;
grant delete on public.entries to authenticated;

grant insert (entry_id, storage_path, alt, position) on public.entry_images to authenticated;
grant update (alt, position) on public.entry_images to authenticated;
grant delete on public.entry_images to authenticated;

-- Functions: nothing is executable by default; then allow exactly what's needed.
revoke execute on all functions in schema private from public, anon, authenticated;
revoke execute on function public.accept_invite(text), public.publish_issue(uuid),
                           public.approve_entry(uuid), public.process_due_issues()
  from public, anon, authenticated;

grant execute on function
  private.is_member(uuid), private.is_admin(uuid), private.is_owner(uuid),
  private.can_create_groups(), private.shares_group_with(uuid), private.issue_is_published(uuid),
  private.can_view_entry(uuid), private.can_edit_entry(uuid),
  private.can_access_entry_image(text, boolean)
  to authenticated;
grant execute on function public.accept_invite(text), public.publish_issue(uuid),
                          public.approve_entry(uuid)
  to authenticated;
grant execute on function public.process_due_issues() to service_role;

-- -----------------------------------------------------------------------------
-- Storage: private bucket for entry images
-- -----------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('entry-images', 'entry-images', false, 5 * 1024 * 1024,
        array['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
on conflict (id) do nothing;

create policy "entry-images: read" on storage.objects
  for select to authenticated
  using (bucket_id = 'entry-images' and private.can_access_entry_image(name, false));
create policy "entry-images: upload" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'entry-images' and private.can_access_entry_image(name, true));
create policy "entry-images: update" on storage.objects
  for update to authenticated
  using (bucket_id = 'entry-images' and private.can_access_entry_image(name, true))
  with check (bucket_id = 'entry-images' and private.can_access_entry_image(name, true));
create policy "entry-images: delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'entry-images' and private.can_access_entry_image(name, true));
