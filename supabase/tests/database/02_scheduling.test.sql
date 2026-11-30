-- Publish-slot maths and the scheduled publishing pass (process_due_issues).
begin;
create extension if not exists pgtap with schema extensions;
select plan(22);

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
create function pg_temp.slot(p_interval text, p_weekday int, p_dom int, p_time text, p_tz text, p_after text)
returns timestamptz language sql as $$
  select private.next_publish_slot(p_interval::public.publish_interval, p_weekday::smallint, p_dom::smallint,
                                   p_time::time, p_tz, p_after::timestamptz);
$$;

-- ---------------------------------------------------------------------------
-- next_publish_slot
-- ---------------------------------------------------------------------------
select is(pg_temp.slot('weekly', 5, 1, '09:00', 'UTC', '2026-12-03 12:00Z'), '2026-12-04 09:00Z',
          'weekly: next Friday from a Thursday');
select is(pg_temp.slot('weekly', 5, 1, '09:00', 'UTC', '2026-12-04 08:59Z'), '2026-12-04 09:00Z',
          'weekly: same day if the time has not passed');
select is(pg_temp.slot('weekly', 5, 1, '09:00', 'UTC', '2026-12-04 09:00Z'), '2026-12-11 09:00Z',
          'weekly: strictly after the given instant');
select is(pg_temp.slot('weekly', 5, 1, '09:00', 'Europe/London', '2026-07-01 00:00Z'), '2026-07-03 08:00Z',
          'weekly: honours the group timezone (BST)');
select is(pg_temp.slot('weekly', 1, 1, '09:00', 'Pacific/Auckland', '2026-12-06 12:00Z'), '2026-12-06 20:00Z',
          'weekly: local date can differ from the UTC date');
select is(pg_temp.slot('fortnightly', 5, 1, '09:00', 'UTC', '2026-12-04 09:00Z'), '2026-12-18 09:00Z',
          'fortnightly: two weeks after a slot');
select is(pg_temp.slot('monthly', 5, 1, '09:00', 'UTC', '2026-11-30 12:00Z'), '2026-12-01 09:00Z',
          'monthly: next 1st of the month');
select is(pg_temp.slot('monthly', 5, 1, '09:00', 'UTC', '2026-12-15 00:00Z'), '2027-01-01 09:00Z',
          'monthly: rolls over the year');

-- ---------------------------------------------------------------------------
-- process_due_issues
-- ---------------------------------------------------------------------------
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'owner@example.com'),
  ('00000000-0000-0000-0000-00000000000c', 'member@example.com');
insert into public.groups (name, slug, created_by, publish_mode) values
  ('Auto', 'auto', '00000000-0000-0000-0000-00000000000a', 'auto'),
  ('Manual', 'manual', '00000000-0000-0000-0000-00000000000a', 'manual');

create temp table g on commit drop as
  select slug, id from public.groups where slug in ('auto', 'manual');
grant select on g to authenticated;
create function pg_temp.open_issue(p_slug text) returns public.issues language sql as $$
  select i.* from public.issues i join g on g.id = i.group_id
   where g.slug = p_slug and i.status <> 'published';
$$;
create function pg_temp.make_due(p_slug text) returns void language sql as $$
  update public.issues set publishes_at = now() - interval '1 minute'
   where id = (pg_temp.open_issue(p_slug)).id;
$$;

-- Empty issue: skipped and rolled to the next slot.
select pg_temp.make_due('auto');
select is((select action from public.process_due_issues() where group_id = (select id from g where slug = 'auto')),
          'skipped', 'an empty due issue is skipped');
select ok((pg_temp.open_issue('auto')).publishes_at > now() and (pg_temp.open_issue('auto')).number = 1,
          'the skipped issue keeps its number and moves to a future slot');

-- Auto issue with a submitted entry: published.
insert into public.entries (issue_id, author_id, title, status)
values ((pg_temp.open_issue('auto')).id, '00000000-0000-0000-0000-00000000000a', 'Hi', 'submitted');
insert into public.entries (issue_id, author_id, title, status)
values ((pg_temp.open_issue('manual')).id, '00000000-0000-0000-0000-00000000000a', 'Hi', 'submitted');
select pg_temp.make_due('auto');
select pg_temp.make_due('manual');

create temp table run1 on commit drop as select * from public.process_due_issues();
select is((select action from run1 join g on g.id = run1.group_id where slug = 'auto'), 'published',
          'a due auto issue with entries is published');
select ok((pg_temp.open_issue('auto')).number = 2 and (pg_temp.open_issue('auto')).publishes_at > now(),
          'publishing opens the next issue in the future');
select is((select action from run1 join g on g.id = run1.group_id where slug = 'manual'), 'awaiting_publish',
          'a due manual issue waits for an admin');
select is((select count(*) from public.process_due_issues()), 0::bigint,
          'a waiting manual issue is left alone on the next run');

-- Admin reschedules a waiting issue: it reopens.
select pg_temp.login('00000000-0000-0000-0000-00000000000a');
select is(pg_temp.affected($q$ update public.issues set publishes_at = now() + interval '2 days'
                               where status = 'awaiting_publish' $q$), 1::bigint,
          'admins can reschedule a waiting issue');
select pg_temp.logout();
select is((pg_temp.open_issue('manual')).status::text, 'open', 'rescheduling a waiting issue reopens it');

-- Admin switches an overdue waiting issue to auto: next run publishes it.
select pg_temp.make_due('manual');
select is((select action from public.process_due_issues()), 'awaiting_publish', 'due again: waiting');
select pg_temp.login('00000000-0000-0000-0000-00000000000a');
select is(pg_temp.affected($q$ update public.issues set publish_mode = 'auto' where status = 'awaiting_publish' $q$),
          1::bigint, 'admins can switch an overdue waiting issue to auto');
select pg_temp.logout();
select is((select action from public.process_due_issues()), 'published', 'the switched issue is published');

-- Schedule changes reschedule the open issue unless it was moved by hand.
select pg_temp.login('00000000-0000-0000-0000-00000000000a');
update public.groups set publish_interval = 'monthly', publish_day_of_month = 15 where slug = 'auto';
select pg_temp.logout();
select is((pg_temp.open_issue('auto')).publishes_at,
          private.next_slot_for_group((select id from g where slug = 'auto'), now()),
          'changing the schedule moves the open issue');

select pg_temp.login('00000000-0000-0000-0000-00000000000a');
update public.issues set publishes_at = '2030-01-01Z' where id = (pg_temp.open_issue('manual')).id;
update public.groups set publish_interval = 'monthly' where slug = 'manual';
select pg_temp.logout();
select is((pg_temp.open_issue('manual')).publishes_at, '2030-01-01Z'::timestamptz,
          'a hand-moved date survives schedule changes');

-- Only the service role may run the publishing pass.
select pg_temp.login('00000000-0000-0000-0000-00000000000a');
select throws_ok($$ select * from public.process_due_issues() $$, '42501', null,
                 'clients cannot run the publishing pass');
select pg_temp.logout();

select * from finish();
rollback;
