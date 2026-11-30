-- Storage policies for the private entry-images bucket, and entry_images rows.
-- Object paths: {group_id}/{issue_id}/{author_id}/{filename}
begin;
create extension if not exists pgtap with schema extensions;
select plan(14);

create function pg_temp.login(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims',
                     json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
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

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'owner@example.com'),
  ('00000000-0000-0000-0000-00000000000c', 'member@example.com'),
  ('00000000-0000-0000-0000-00000000000d', 'member2@example.com'),
  ('00000000-0000-0000-0000-00000000000e', 'outsider@example.com');
insert into public.groups (name, slug, created_by)
values ('Friends', 'friends', '00000000-0000-0000-0000-00000000000a');
insert into public.group_members (group_id, user_id)
select id, u from public.groups, (values ('00000000-0000-0000-0000-00000000000c'::uuid),
                                         ('00000000-0000-0000-0000-00000000000d'::uuid)) v(u);

-- p(author) = the storage folder for that author's entry in issue #1
create temp table ctx on commit drop as
  select g.id as gid, i.id as iid from public.groups g join public.issues i on i.group_id = g.id;
grant select on ctx to authenticated;
create function pg_temp.p(p_author text, p_file text default 'a.webp') returns text language sql as $$
  select gid || '/' || iid || '/' || p_author || '/' || p_file from ctx;
$$;

insert into public.entries (issue_id, author_id, title, status)
select iid, '00000000-0000-0000-0000-00000000000c', 'With picture', 'submitted' from ctx;
insert into public.entries (issue_id, author_id, title, status)
select iid, '00000000-0000-0000-0000-00000000000d', 'Draft with picture', 'draft' from ctx;

-- Uploads ---------------------------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select lives_ok(
  format($$ insert into storage.objects (bucket_id, name) values ('entry-images', %L) $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000c')),
  'members can upload into their own folder');
select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values ('entry-images', %L) $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000d', 'sneaky.webp')),
  '42501', null, 'members cannot upload into someone else''s folder');
select throws_ok(
  $$ insert into storage.objects (bucket_id, name) values ('entry-images', 'loose-file.webp') $$,
  '42501', null, 'paths outside the folder scheme are rejected');
select lives_ok(
  format($$ insert into public.entry_images (entry_id, storage_path)
            select id, %L from public.entries where author_id = auth.uid() $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000c')),
  'authors can attach an image to their entry');
select throws_ok(
  format($$ insert into public.entry_images (entry_id, storage_path)
            select id, %L from public.entries where author_id = auth.uid() $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000d', 'x.webp')),
  '22023', null, 'image rows must point inside the entry''s folder');

select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select lives_ok(
  format($$ insert into storage.objects (bucket_id, name) values ('entry-images', %L) $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000d')),
  'second member uploads an image for their draft');

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values ('entry-images', %L) $$,
         pg_temp.p('00000000-0000-0000-0000-00000000000e')),
  '42501', null, 'outsiders cannot upload');

-- Reads before publication ----------------------------------------------------
select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select is((select count(*) from storage.objects where name = pg_temp.p('00000000-0000-0000-0000-00000000000c')),
          0::bigint, 'members cannot see others'' images before publication');

select pg_temp.login('00000000-0000-0000-0000-00000000000a');
select is((select count(*) from storage.objects), 2::bigint, 'admins can see all images in their group');

-- Publish, then read again ----------------------------------------------------
select pg_temp.logout();
select private.publish_issue((select iid from ctx), null);

select pg_temp.login('00000000-0000-0000-0000-00000000000d');
select is((select count(*) from storage.objects where name = pg_temp.p('00000000-0000-0000-0000-00000000000c')),
          1::bigint, 'members see images of published entries');
select is((select count(*) from public.entry_images), 1::bigint, 'and their entry_images rows');
select is(pg_temp.affected(format($$ delete from storage.objects where name = %L $$,
                                  pg_temp.p('00000000-0000-0000-0000-00000000000c'))),
          0::bigint, 'members cannot delete others'' images');

select pg_temp.login('00000000-0000-0000-0000-00000000000c');
select is((select count(*) from storage.objects where name = pg_temp.p('00000000-0000-0000-0000-00000000000d')),
          0::bigint, 'images on draft entries stay private after publication');

select pg_temp.login('00000000-0000-0000-0000-00000000000e');
select is((select count(*) from storage.objects), 0::bigint, 'outsiders see no images');

select pg_temp.logout();
select * from finish();
rollback;
