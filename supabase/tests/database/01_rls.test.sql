-- RLS, column privileges, invites, publishing and storage policies.
-- Runs under `supabase db test` and scripts/db/test.sh.
begin;
create extension if not exists pgtap with schema extensions;
select plan(54);

-- ---------------------------------------------------------------------------
-- Helpers: act as a signed-in user (same claims PostgREST sets), or as anon.
-- ---------------------------------------------------------------------------
create function pg_temp.login(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims',
                     json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
end $$;
create function pg_temp.as_anon() returns void language plpgsql as $$
begin
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  perform set_config('role', 'anon', true);
end $$;
create function pg_temp.logout() returns void language plpgsql as $$
begin
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', '', true);
end $$;

create function pg_temp.affected(p_sql text) returns bigint language plpgsql as $$
declare n bigint;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end $$;
create function pg_temp.scalar(p_sql text) returns text language plpgsql as $$
declare v text;
begin
  execute p_sql into v;
  return v;
end $$;

-- Fixtures (as postgres) ----------------------------------------------------
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'owner@example.com'),
  ('00000000-0000-0000-0000-00000000000b', 'admin@example.com'),
  ('00000000-0000-0000-0000-00000000000c', 'member@example.com'),
  ('00000000-0000-0000-0000-00000000000d', 'member2@example.com'),
  ('00000000-0000-0000-0000-00000000000e', 'outsider@example.com'),
  ('00000000-0000-0000-0000-00000000000f', 'late@example.com'),
  ('00000000-0000-0000-0000-000000000010', 'invitee@example.com');
update public.profiles set can_create_groups = true where id = '00000000-0000-0000-0000-00000000000a';

select is((select display_name from public.profiles where id = '00000000-0000-0000-0000-00000000000c'),
          'member', 'profile is created for new auth users');

-- ---------------------------------------------------------------------------
-- Groups
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000a');
select lives_ok(
  $$ insert into public.groups (name, slug) values ('Friends', 'friends') $$,
  'a flagged user can create a group');
select is((select role::text from public.group_members m join public.groups g on g.id = m.group_id
            where g.slug = 'friends' and m.user_id = '00000000-0000-0000-0000-00000000000a'),
          'owner', 'the creator becomes owner');
select ok((select publishes_at > now() and number = 1 and status = 'open'
             from public.issues i join public.groups g on g.id = i.group_id where g.slug = 'friends'),
          'issue #1 opens with a future publish date');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select throws_ok(
  $$ insert into public.groups (name, slug) values ('Nope', 'nope') $$,
  '42501', null, 'an unflagged user cannot create a group');

select pg_temp.logout();
create temp table ids on commit drop as
  select g.id as gid, i.id as issue1 from public.groups g join public.issues i on i.group_id = g.id
   where g.slug = 'friends';
grant select on ids to authenticated, anon;
insert into public.group_members (group_id, user_id, role)
select gid, u, r::public.group_role from ids, (values
  ('00000000-0000-0000-0000-00000000000b'::uuid, 'admin'),
  ('00000000-0000-0000-0000-00000000000c'::uuid, 'member'),
  ('00000000-0000-0000-0000-00000000000d'::uuid, 'member'),
  ('00000000-0000-0000-0000-00000000000f'::uuid, 'member')) v(u, r);

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select is((select count(*) from public.groups), 0::bigint, 'outsiders cannot see the group');
select is((select count(*) from public.profiles), 1::bigint, 'outsiders only see their own profile');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is((select count(*) from public.groups), 1::bigint, 'members can see their group');
select is((select count(*) from public.profiles), 5::bigint, 'members see group-mates'' profiles');
select is(pg_temp.affected($q$ update public.groups set name = 'Hacked' $q$),
          0::bigint, 'members cannot change group settings');
select throws_ok(
  $$ update public.profiles set can_create_groups = true where id = auth.uid() $$,
  '42501', null, 'users cannot grant themselves the group-creation flag');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select is(pg_temp.affected($q$ update public.groups set name = 'Pals', publish_interval = 'monthly' $q$),
          1::bigint, 'admins can change group settings');
select throws_ok(
  $$ update public.groups set created_by = auth.uid() $$,
  '42501', null, 'admins cannot change created_by (column not granted)');
select throws_ok(
  $$ update public.groups set theme = '{"preset": "classic", "css": "body{}"}' $$,
  '23514', null, 'themes reject unknown keys such as raw CSS');

-- ---------------------------------------------------------------------------
-- Memberships
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select throws_ok(
  $$ insert into public.group_members (group_id, user_id) select gid, '00000000-0000-0000-0000-00000000000e' from ids $$,
  '42501', null, 'members cannot add people directly');
select is(pg_temp.affected($q$ update public.group_members set role = 'admin' where user_id = auth.uid() $q$),
          0::bigint, 'members cannot promote themselves');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select throws_ok(
  $$ delete from public.group_members where user_id = '00000000-0000-0000-0000-00000000000a' $$,
  'P0001', 'the group owner cannot be removed', 'admins cannot remove the owner');
select throws_ok(
  $$ update public.group_members set role = 'owner' where user_id = '00000000-0000-0000-0000-00000000000c' $$,
  'P0001', null, 'admins cannot hand out ownership');

-- ---------------------------------------------------------------------------
-- Entries before publication
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select lives_ok(
  $$ insert into public.entries (issue_id, title, body_md) select issue1, 'Hello', '# Hi' from ids $$,
  'members can write a draft entry');
select throws_ok(
  $$ insert into public.entries (issue_id, title) select issue1, 'Second' from ids $$,
  '23505', null, 'one entry per person per issue');
select throws_ok(
  $$ insert into public.entries (issue_id, author_id, title)
     select issue1, '00000000-0000-0000-0000-00000000000d', 'Forged' from ids $$,
  '42501', null, 'cannot write an entry as someone else');
select throws_ok(
  $$ update public.entries set approval = 'approved' $$,
  '42501', null, 'authors cannot set approval directly');
select is(pg_temp.scalar($q$ update public.entries set status = 'submitted' returning approval $q$),
          'approved', 'submitting before publication approves automatically');

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select throws_ok(
  $$ insert into public.entries (issue_id, title) select issue1, 'Intruder' from ids $$,
  '42501', null, 'outsiders cannot write entries');

select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select is((select count(*) from public.entries), 0::bigint, 'other members cannot see entries before publication');
select is(pg_temp.affected($q$ update public.entries set title = 'Vandalised' $q$),
          0::bigint, 'other members cannot edit someone else''s entry');
select lives_ok(
  $$ insert into public.entries (issue_id, title) select issue1, 'My draft' from ids $$,
  'second member writes a draft');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select is((select count(*) from public.entries), 2::bigint, 'admins see all entries, drafts included');
select is(pg_temp.affected($q$ update public.entries set body_md = 'Edited by admin' where author_id = '00000000-0000-0000-0000-00000000000c' $q$),
          1::bigint, 'admins can edit anyone''s entry');

-- ---------------------------------------------------------------------------
-- Rescheduling
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is(pg_temp.affected($q$ update public.issues set publishes_at = now() + interval '1 day' $q$),
          0::bigint, 'members cannot move the publish date');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select throws_ok(
  $$ update public.issues set publishes_at = now() - interval '1 day' $$,
  '22023', null, 'admins cannot move the publish date into the past');
select is(pg_temp.scalar($q$ update public.issues set publishes_at = now() + interval '3 days' returning publishes_at_overridden $q$),
          'true', 'admins can move the publish date; it is marked as overridden');

-- ---------------------------------------------------------------------------
-- Publishing
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select throws_ok(
  $$ select public.publish_issue((select issue1 from ids)) $$,
  '42501', null, 'members cannot publish');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select isnt((select public.publish_issue((select issue1 from ids))), null, 'admins can publish');
select is((select status::text from public.issues where id = (select issue1 from ids)),
          'published', 'the issue is published');
select is((select number from public.issues where status = 'open'), 2, 'issue #2 opens automatically');
select is(pg_temp.affected($q$ update public.issues set publishes_at = now() + interval '9 days' where id = (select issue1 from ids) $q$),
          0::bigint, 'published issues cannot be rescheduled');

select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select is((select count(*) from public.entries where author_id = '00000000-0000-0000-0000-00000000000c'),
          1::bigint, 'members see submitted entries once published');
select is((select count(*) from public.entries where status = 'draft' and author_id <> auth.uid()),
          0::bigint, 'drafts stay private after publication');

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select is((select count(*) from public.entries), 0::bigint, 'outsiders still see nothing');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is(pg_temp.scalar($q$ update public.entries set body_md = 'Typo fixed' where author_id = auth.uid() returning edited_after_publish $q$),
          'true', 'authors can still edit after publication; flagged as edited');
select is(pg_temp.affected($q$ delete from public.entries where author_id = auth.uid() $q$),
          0::bigint, 'authors cannot delete entries from a published issue');

-- ---------------------------------------------------------------------------
-- Late entries
-- ---------------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select is(pg_temp.scalar($q$ update public.entries set status = 'submitted' where author_id = auth.uid() returning approval $q$),
          'approved', 'late entries on an auto issue are approved immediately');

select pg_temp.logout();
update public.issues set publish_mode = 'manual' where id = (select issue1 from ids);

select pg_temp.login('00000000-0000-0000-0000-00000000000f');
select is(pg_temp.scalar($q$ insert into public.entries (issue_id, title, status) select issue1, 'Late!', 'submitted' from ids returning approval $q$),
          'pending', 'late entries on a manual issue wait for approval');
select throws_ok(
  $$ select public.approve_entry((select id from public.entries where author_id = auth.uid())) $$,
  '42501', null, 'authors cannot approve their own late entry');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is((select count(*) from public.entries where author_id = '00000000-0000-0000-0000-00000000000f'),
          0::bigint, 'pending late entries are hidden from members');

select pg_temp.login('00000000-0000-0000-0000-00000000000b');
select lives_ok(
  $$ select public.approve_entry((select id from public.entries where author_id = '00000000-0000-0000-0000-00000000000f')) $$,
  'admins can approve late entries');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is((select count(*) from public.entries where author_id = '00000000-0000-0000-0000-00000000000f'),
          1::bigint, 'approved late entries become visible');

-- ---------------------------------------------------------------------------
-- Invites
-- ---------------------------------------------------------------------------
select pg_temp.logout();
insert into public.invites (group_id, email, token_hash)
select gid, 'Invitee@Example.com', encode(sha256(convert_to('secret-token', 'UTF8')), 'hex') from ids;

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select throws_ok(
  $$ select public.accept_invite('secret-token') $$,
  'P0001', null, 'an invite cannot be used by a different email address');

select pg_temp.login('00000000-0000-0000-0000-000000000010');
select is((select public.accept_invite('secret-token')), (select gid from ids),
          'the invited email can accept (case-insensitive)');
select is((select role::text from public.group_members where user_id = auth.uid()), 'member',
          'the invitee joins with the invited role');
select throws_ok(
  $$ select public.accept_invite('secret-token') $$,
  'P0001', null, 'invites are single-use');

-- ---------------------------------------------------------------------------
-- Anonymous access
-- ---------------------------------------------------------------------------
select pg_temp.as_anon();
select throws_ok($$ select * from public.entries $$, '42501', null, 'anon has no table access');
select throws_ok($$ select public.accept_invite('x') $$, '42501', null, 'anon cannot call RPCs');

select pg_temp.logout();
select * from finish();
rollback;
