-- Posted clips: who can post, credit, see, edit and delete a clip; how a
-- filmer curates a portfolio from clips they're credited on; who can read and
-- write the video objects; and the two read RPCs behind a spot's filmer tags
-- and a filmer's WORKS AT section.
--
-- Run with `supabase test db` against a freshly reset local stack. Relies on
-- the seed's role fixtures (seed.sql):
--   1111… skater  -- plain skater, posts clips and credits filmers
--   2222… filmer  -- active and live
--   3333… paused  -- filmer capability paused at 3 strikes
--   4444… shop    -- industry, not a filmer; used as "a stranger"
-- and adds:
--   6666… a second live filmer, so "credited on it" has someone to compare to
--   7777… went live once, capability since revoked, never paused -- the case
--         that proves a tag needs an *active* capability, not just went_live_at
-- Everything runs in one transaction that is rolled back.

begin;

create extension if not exists pgtap with schema extensions;
set search_path = public, extensions;

select plan(70);

-- ---------------------------------------------------------------------------
-- Fixtures, inserted as postgres so they bypass RLS (triggers still fire)
-- ---------------------------------------------------------------------------

insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data)
values
  ('00000000-0000-0000-0000-000000000000', '66666666-6666-4666-8666-666666666666',
   'authenticated', 'authenticated', 'filmer2@spotcheck.test', '{"username":"rider_park"}'),
  ('00000000-0000-0000-0000-000000000000', '77777777-7777-4777-8777-777777777777',
   'authenticated', 'authenticated', 'revoked@spotcheck.test', '{"username":"rider_gone"}');

insert into public.filmer_profiles
  (user_id, hourly_rate_cents, gear_review_status, background_check_status, went_live_at)
values
  ('66666666-6666-4666-8666-666666666666', 5000, 'passed', 'passed', now()),
  ('77777777-7777-4777-8777-777777777777', 5000, 'passed', 'passed', now() - interval '30 days');

insert into public.profile_capabilities (user_id, capability, status, granted_at)
values
  ('66666666-6666-4666-8666-666666666666', 'filmer', 'active', now()),
  ('77777777-7777-4777-8777-777777777777', 'filmer', 'active', now() - interval '30 days');

update public.profiles
   set first_name = 'Dee', last_name = 'Okafor',
       avatar_url = '22222222-2222-4222-8222-222222222222/avatar.jpg'
 where id = '22222222-2222-4222-8222-222222222222';

insert into public.spots (id, owner_id, name, city, spot_type, difficulty, is_public, lat, lng)
values
  ('c1000000-0000-4000-8000-000000000001', '11111111-1111-4111-8111-111111111111',
   'Copley Test Ledges', 'Boston', 'street', 'intermediate', true, 42.3493, -71.0767),
  ('c1000000-0000-4000-8000-000000000002', '44444444-4444-4444-8444-444444444444',
   'Private Courtyard', 'Boston', 'street', 'intermediate', false, 42.3600, -71.0530),
  ('c1000000-0000-4000-8000-000000000003', null,
   'Southie Bank', 'Boston', 'street', 'beginner', true, 42.3380, -71.0452);

-- The paused filmer was live when they were credited; pausing comes after.
update public.profile_capabilities set status = 'active'
 where user_id = '33333333-3333-4333-8333-333333333333' and capability = 'filmer';

insert into public.clips (id, poster_id, credited_filmer_id, spot_id, video_path, visibility)
values
  -- spot 1, public, crediting 2222: one the filmer posted, one a skater posted
  ('cc000000-0000-4000-8000-000000000001', '22222222-2222-4222-8222-222222222222',
   '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000001',
   '22222222-2222-4222-8222-222222222222/k1.mp4', 'public'),
  ('cc000000-0000-4000-8000-000000000002', '11111111-1111-4111-8111-111111111111',
   '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000001',
   '11111111-1111-4111-8111-111111111111/k2.mp4', 'public'),
  -- spot 1, public, crediting the second filmer
  ('cc000000-0000-4000-8000-000000000003', '11111111-1111-4111-8111-111111111111',
   '66666666-6666-4666-8666-666666666666', 'c1000000-0000-4000-8000-000000000001',
   '11111111-1111-4111-8111-111111111111/k3.mp4', 'public'),
  -- spot 1, PRIVATE, crediting 2222: must not add to any count
  ('cc000000-0000-4000-8000-000000000004', '22222222-2222-4222-8222-222222222222',
   '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000001',
   '22222222-2222-4222-8222-222222222222/k4.mov', 'private'),
  -- spot 2 (4444's private spot), public, crediting 2222
  ('cc000000-0000-4000-8000-000000000005', '22222222-2222-4222-8222-222222222222',
   '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000002',
   '22222222-2222-4222-8222-222222222222/k5.mp4', 'public'),
  -- spot 3, public, crediting 2222
  ('cc000000-0000-4000-8000-000000000006', '11111111-1111-4111-8111-111111111111',
   '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000003',
   '11111111-1111-4111-8111-111111111111/k6.mp4', 'public'),
  -- spot 1, public, crediting the (soon to be) paused filmer
  ('cc000000-0000-4000-8000-000000000007', '33333333-3333-4333-8333-333333333333',
   '33333333-3333-4333-8333-333333333333', 'c1000000-0000-4000-8000-000000000001',
   '33333333-3333-4333-8333-333333333333/k7.mp4', 'public'),
  -- spot 1, public, crediting the (soon to be) revoked filmer
  ('cc000000-0000-4000-8000-000000000008', '77777777-7777-4777-8777-777777777777',
   '77777777-7777-4777-8777-777777777777', 'c1000000-0000-4000-8000-000000000001',
   '77777777-7777-4777-8777-777777777777/k8.mp4', 'public'),
  -- spot 1, public, crediting nobody
  ('cc000000-0000-4000-8000-000000000009', '11111111-1111-4111-8111-111111111111',
   null, 'c1000000-0000-4000-8000-000000000001',
   '11111111-1111-4111-8111-111111111111/k9.mp4', 'public'),
  -- spot 1, PRIVATE, posted by the skater, crediting the second filmer
  ('cc000000-0000-4000-8000-000000000010', '11111111-1111-4111-8111-111111111111',
   '66666666-6666-4666-8666-666666666666', 'c1000000-0000-4000-8000-000000000001',
   '11111111-1111-4111-8111-111111111111/k10.mp4', 'private');

update public.profile_capabilities set status = 'paused'
 where user_id = '33333333-3333-4333-8333-333333333333' and capability = 'filmer';
update public.profile_capabilities set status = 'revoked', revoked_at = now()
 where user_id = '77777777-7777-4777-8777-777777777777' and capability = 'filmer';

insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
values
  ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000001', 0),
  ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000002', 1);

insert into storage.objects (bucket_id, name)
values
  ('clips', '22222222-2222-4222-8222-222222222222/k1.mp4'),
  ('clips', '11111111-1111-4111-8111-111111111111/k10.mp4'),
  ('clips', '11111111-1111-4111-8111-111111111111/orphan.mp4');

-- ---------------------------------------------------------------------------
-- Shape
-- ---------------------------------------------------------------------------

select has_table('public', 'clips', 'clips exists');
select has_table('public', 'filmer_portfolio_clips', 'filmer_portfolio_clips exists');
select has_function('public', 'spot_filmers', array['uuid'], 'spot_filmers(uuid) exists');
select has_function('public', 'filmer_spots', array['uuid'], 'filmer_spots(uuid) exists');
select col_has_default('public', 'clips', 'created_at', 'clips.created_at has a default');

select results_eq(
  $$select public, file_size_limit, allowed_mime_types
      from storage.buckets where id = 'clips'$$,
  $$values (false, 524288000::bigint,
            array['video/mp4', 'video/quicktime', 'video/x-m4v'])$$,
  'clips is a private video bucket with the filmer-portfolio size limit');

-- ---------------------------------------------------------------------------
-- spot_filmers / filmer_spots (read before anything below mutates clips)
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"44444444-4444-4444-8444-444444444444","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$select filmer_id, username, first_name, last_name, avatar_url, clip_count
      from public.spot_filmers('c1000000-0000-4000-8000-000000000001')$$,
  $$values
      ('22222222-2222-4222-8222-222222222222'::uuid, 'rider_okafor', 'Dee'::text,
       'Okafor'::text, '22222222-2222-4222-8222-222222222222/avatar.jpg'::text, 2),
      ('66666666-6666-4666-8666-666666666666'::uuid, 'rider_park', null::text,
       null::text, null::text, 1)$$,
  'spot_filmers: live, active filmers with public credited clips, most clips first; '
  'private clips, uncredited clips, paused and revoked filmers do not count');

select results_eq(
  $$select filmer_id, clip_count
      from public.spot_filmers('c1000000-0000-4000-8000-000000000002')$$,
  $$values ('22222222-2222-4222-8222-222222222222'::uuid, 1)$$,
  'spot_filmers: the owner of a private spot sees its filmer tags');

select results_eq(
  $$select id, name, city, clip_count
      from public.filmer_spots('22222222-2222-4222-8222-222222222222')$$,
  $$values
      ('c1000000-0000-4000-8000-000000000001'::uuid, 'Copley Test Ledges', 'Boston', 2),
      ('c1000000-0000-4000-8000-000000000002'::uuid, 'Private Courtyard',  'Boston', 1),
      ('c1000000-0000-4000-8000-000000000003'::uuid, 'Southie Bank',       'Boston', 1)$$,
  'filmer_spots: the private spot is listed for its owner');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select is_empty(
  $$select * from public.spot_filmers('c1000000-0000-4000-8000-000000000002')$$,
  'spot_filmers: someone else''s private spot leaks nothing');

select results_eq(
  $$select id, clip_count
      from public.filmer_spots('22222222-2222-4222-8222-222222222222')$$,
  $$values
      ('c1000000-0000-4000-8000-000000000001'::uuid, 2),
      ('c1000000-0000-4000-8000-000000000003'::uuid, 1)$$,
  'filmer_spots: visible spots with public credited clips only, most clips first');

reset role;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;

select throws_ok(
  $$select * from public.spot_filmers('c1000000-0000-4000-8000-000000000001')$$,
  '42501', null, 'signed-out visitors cannot call spot_filmers');

select throws_ok(
  $$select * from public.filmer_spots('22222222-2222-4222-8222-222222222222')$$,
  '42501', null, 'signed-out visitors cannot call filmer_spots');

reset role;

-- ---------------------------------------------------------------------------
-- Posting a clip
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select lives_ok(
  $$insert into public.clips (id, poster_id, credited_filmer_id, spot_id, video_path, caption)
    values ('cc000000-0000-4000-8000-000000000020', '11111111-1111-4111-8111-111111111111',
            '22222222-2222-4222-8222-222222222222', 'c1000000-0000-4000-8000-000000000003',
            '11111111-1111-4111-8111-111111111111/k20.mp4', 'Line at Southie')$$,
  'a skater can post a clip at a public spot crediting a live filmer');

select is(
  (select created_at from public.clips where id = 'cc000000-0000-4000-8000-000000000020'),
  now(), 'created_at defaults to now()');

select is(
  (select visibility::text from public.clips where id = 'cc000000-0000-4000-8000-000000000020'),
  'public', 'a clip is public unless the poster says otherwise');

select lives_ok(
  $$insert into public.clips (poster_id, video_path, visibility)
    values ('11111111-1111-4111-8111-111111111111',
            '11111111-1111-4111-8111-111111111111/k21.mp4', 'private')$$,
  'a clip needs no spot and no credit');

select throws_ok(
  $$insert into public.clips (poster_id, credited_filmer_id, video_path)
    values ('11111111-1111-4111-8111-111111111111', '44444444-4444-4444-8444-444444444444',
            '11111111-1111-4111-8111-111111111111/bad1.mp4')$$,
  '22023', null, 'crediting someone who is not a filmer is refused');

select throws_ok(
  $$insert into public.clips (poster_id, credited_filmer_id, video_path)
    values ('11111111-1111-4111-8111-111111111111', '33333333-3333-4333-8333-333333333333',
            '11111111-1111-4111-8111-111111111111/bad2.mp4')$$,
  '22023', null, 'crediting a paused filmer is refused');

select throws_ok(
  $$insert into public.clips (poster_id, credited_filmer_id, video_path)
    values ('11111111-1111-4111-8111-111111111111', '77777777-7777-4777-8777-777777777777',
            '11111111-1111-4111-8111-111111111111/bad3.mp4')$$,
  '22023', null, 'crediting a filmer whose capability was revoked is refused');

select throws_ok(
  $$insert into public.clips (poster_id, video_path)
    values ('22222222-2222-4222-8222-222222222222',
            '22222222-2222-4222-8222-222222222222/bad4.mp4')$$,
  '42501', null, 'nobody can post a clip as someone else');

select throws_ok(
  $$insert into public.clips (poster_id, video_path)
    values ('11111111-1111-4111-8111-111111111111',
            '22222222-2222-4222-8222-222222222222/k1.mp4')$$,
  '23514', null,
  'a clip''s video must sit under its poster''s own prefix (no pointing at someone else''s object)');

select throws_ok(
  $$insert into public.clips (poster_id, video_path, visibility)
    values ('11111111-1111-4111-8111-111111111111',
            '11111111-1111-4111-8111-111111111111/k10.mp4', 'public')$$,
  '23505', null,
  'one video backs one clip (a second, public row cannot re-expose a private clip''s video)');

select throws_ok(
  $$insert into public.clips (poster_id, spot_id, video_path)
    values ('11111111-1111-4111-8111-111111111111', 'c1000000-0000-4000-8000-000000000002',
            '11111111-1111-4111-8111-111111111111/bad5.mp4')$$,
  '42501', null, 'a clip cannot be tagged at a spot its poster cannot see');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select lives_ok(
  $$insert into public.clips (id, poster_id, credited_filmer_id, video_path)
    values ('cc000000-0000-4000-8000-000000000022', '22222222-2222-4222-8222-222222222222',
            '22222222-2222-4222-8222-222222222222',
            '22222222-2222-4222-8222-222222222222/k22.mp4')$$,
  'a filmer can post their own clip credited to themselves');

reset role;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;

select throws_ok(
  $$insert into public.clips (poster_id, video_path)
    values ('11111111-1111-4111-8111-111111111111',
            '11111111-1111-4111-8111-111111111111/anon.mp4')$$,
  '42501', null, 'signed-out visitors cannot post clips');

reset role;

-- ---------------------------------------------------------------------------
-- Reading clips
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"44444444-4444-4444-8444-444444444444","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from public.clips where id = 'cc000000-0000-4000-8000-000000000001'),
  'a public clip is readable by any signed-in user');
select ok(not exists(select 1 from public.clips where id = 'cc000000-0000-4000-8000-000000000010'),
  'a private clip is hidden from someone who neither posted nor is credited on it');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from public.clips where id = 'cc000000-0000-4000-8000-000000000010'),
  'the poster can read their private clip');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"66666666-6666-4666-8666-666666666666","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from public.clips where id = 'cc000000-0000-4000-8000-000000000010'),
  'the credited filmer can read a private clip they are credited on');

reset role;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;

select is((select count(*)::int from public.clips), 0,
  'signed-out visitors read no clips, public or not');

reset role;

-- ---------------------------------------------------------------------------
-- Editing and deleting clips
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"44444444-4444-4444-8444-444444444444","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$with changed as (
      update public.clips set caption = 'hijacked'
       where id = 'cc000000-0000-4000-8000-000000000009' returning 1)
    select count(*)::int from changed$$,
  $$values (0)$$, 'someone else cannot edit a clip');

select results_eq(
  $$with gone as (
      delete from public.clips where id = 'cc000000-0000-4000-8000-000000000009' returning 1)
    select count(*)::int from gone$$,
  $$values (0)$$, 'someone else cannot delete a clip');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"66666666-6666-4666-8666-666666666666","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$with changed as (
      update public.clips set visibility = 'public'
       where id = 'cc000000-0000-4000-8000-000000000010' returning 1)
    select count(*)::int from changed$$,
  $$values (0)$$, 'the credited filmer cannot edit a clip they did not post');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$with changed as (
      update public.clips
         set caption = 'Back tail', spot_id = 'c1000000-0000-4000-8000-000000000003',
             visibility = 'private'
       where id = 'cc000000-0000-4000-8000-000000000009' returning 1)
    select count(*)::int from changed$$,
  $$values (1)$$, 'the poster can change caption, spot and visibility');

select throws_ok(
  $$update public.clips set poster_id = '44444444-4444-4444-8444-444444444444'
     where id = 'cc000000-0000-4000-8000-000000000009'$$,
  '42501', null, 'poster_id cannot change after insert');

select throws_ok(
  $$update public.clips set credited_filmer_id = '66666666-6666-4666-8666-666666666666'
     where id = 'cc000000-0000-4000-8000-000000000009'$$,
  '42501', null, 'credited_filmer_id cannot change after insert');

select throws_ok(
  $$update public.clips set video_path = '11111111-1111-4111-8111-111111111111/other.mp4'
     where id = 'cc000000-0000-4000-8000-000000000009'$$,
  '42501', null, 'video_path cannot change after insert');

select throws_ok(
  $$update public.clips set spot_id = 'c1000000-0000-4000-8000-000000000002'
     where id = 'cc000000-0000-4000-8000-000000000009'$$,
  '42501', null, 'a clip cannot be moved to a spot its poster cannot see');

select results_eq(
  $$with gone as (
      delete from public.clips where id = 'cc000000-0000-4000-8000-000000000009' returning 1)
    select count(*)::int from gone$$,
  $$values (1)$$, 'the poster can delete their clip');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"33333333-3333-4333-8333-333333333333","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$with changed as (
      update public.clips set caption = 'still mine'
       where id = 'cc000000-0000-4000-8000-000000000007' returning 1)
    select count(*)::int from changed$$,
  $$values (1)$$,
  'a clip crediting a filmer who was paused later can still be edited');

reset role;

-- The credit rule holds on every path that could set the column, not just a
-- client insert: re-crediting is out of the client's grant, but service role
-- and migrations can still try.
select throws_ok(
  $$update public.clips set credited_filmer_id = '44444444-4444-4444-8444-444444444444'
     where id = 'cc000000-0000-4000-8000-000000000003'$$,
  '22023', null, 'even a privileged re-credit must name an active filmer');

-- ---------------------------------------------------------------------------
-- Portfolio
-- ---------------------------------------------------------------------------

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select lives_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000006', 2)$$,
  'a filmer can add a public clip they are credited on, even one a skater posted');

select throws_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000004', 3)$$,
  '42501', null, 'a private clip cannot go in a portfolio');

select throws_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000003', 4)$$,
  '42501', null, 'a filmer cannot add a clip credited to another filmer');

select results_eq(
  $$with moved as (
      update public.filmer_portfolio_clips
         set position = case clip_id
                          when 'cc000000-0000-4000-8000-000000000001' then 1
                          else 0 end
       where filmer_id = '22222222-2222-4222-8222-222222222222'
         and clip_id in ('cc000000-0000-4000-8000-000000000001',
                         'cc000000-0000-4000-8000-000000000002')
      returning 1)
    select count(*)::int from moved$$,
  $$values (2)$$, 'a filmer can swap two positions in one statement');

select results_eq(
  $$select clip_id from public.filmer_portfolio_clips
     where filmer_id = '22222222-2222-4222-8222-222222222222' order by position$$,
  $$values ('cc000000-0000-4000-8000-000000000002'::uuid),
           ('cc000000-0000-4000-8000-000000000001'::uuid),
           ('cc000000-0000-4000-8000-000000000006'::uuid)$$,
  'the portfolio reads back in the new order');

select throws_ok(
  $$update public.filmer_portfolio_clips set clip_id = 'cc000000-0000-4000-8000-000000000005'
     where filmer_id = '22222222-2222-4222-8222-222222222222'
       and clip_id = 'cc000000-0000-4000-8000-000000000006'$$,
  '42501', null, 'a portfolio entry can be reordered, not repointed at another clip');

select throws_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000005', 0)$$,
  '23505', null, 'two portfolio clips cannot share a position');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select throws_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('22222222-2222-4222-8222-222222222222', 'cc000000-0000-4000-8000-000000000020', 5)$$,
  '42501', null, 'nobody can add to someone else''s portfolio');

select throws_ok(
  $$insert into public.filmer_portfolio_clips (filmer_id, clip_id, position)
    values ('11111111-1111-4111-8111-111111111111', 'cc000000-0000-4000-8000-000000000002', 0)$$,
  '42501', null, 'posting a clip does not let you portfolio it; being credited does');

select results_eq(
  $$with moved as (
      update public.filmer_portfolio_clips set position = 9
       where filmer_id = '22222222-2222-4222-8222-222222222222' returning 1)
    select count(*)::int from moved$$,
  $$values (0)$$, 'nobody can reorder someone else''s portfolio');

select results_eq(
  $$with gone as (
      delete from public.filmer_portfolio_clips
       where filmer_id = '22222222-2222-4222-8222-222222222222' returning 1)
    select count(*)::int from gone$$,
  $$values (0)$$, 'nobody can remove from someone else''s portfolio');

select is(
  (select count(*)::int from public.filmer_portfolio_clips
    where filmer_id = '22222222-2222-4222-8222-222222222222'),
  3, 'a portfolio is readable by any signed-in user');

-- The poster making a portfolioed clip private takes it out of the portfolio,
-- so "only public clips" stays true without the filmer having to act.
update public.clips set visibility = 'private'
 where id = 'cc000000-0000-4000-8000-000000000002';

reset role;

select is(
  (select count(*)::int from public.filmer_portfolio_clips
    where clip_id = 'cc000000-0000-4000-8000-000000000002'),
  0, 'a clip made private drops out of the portfolio');

select set_config('request.jwt.claims',
  '{"sub":"22222222-2222-4222-8222-222222222222","role":"authenticated"}', true);
set local role authenticated;

select results_eq(
  $$with gone as (
      delete from public.filmer_portfolio_clips
       where filmer_id = '22222222-2222-4222-8222-222222222222'
         and clip_id = 'cc000000-0000-4000-8000-000000000006' returning 1)
    select count(*)::int from gone$$,
  $$values (1)$$, 'a filmer can remove a clip from their portfolio');

delete from public.clips where id = 'cc000000-0000-4000-8000-000000000001';

reset role;

select is(
  (select count(*)::int from public.filmer_portfolio_clips
    where clip_id = 'cc000000-0000-4000-8000-000000000001'),
  0, 'deleting a clip removes it from the portfolio');

-- ---------------------------------------------------------------------------
-- Video objects in the clips bucket
-- ---------------------------------------------------------------------------

-- k1's row is gone now; put a public clip back behind an object to read.
insert into storage.objects (bucket_id, name)
values ('clips', '11111111-1111-4111-8111-111111111111/k3.mp4');

select set_config('request.jwt.claims',
  '{"sub":"44444444-4444-4444-8444-444444444444","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from storage.objects
                  where bucket_id = 'clips'
                    and name = '11111111-1111-4111-8111-111111111111/k3.mp4'),
  'a public clip''s video is readable by any signed-in user');
select ok(not exists(select 1 from storage.objects
                      where bucket_id = 'clips'
                        and name = '11111111-1111-4111-8111-111111111111/k10.mp4'),
  'a private clip''s video is hidden from a stranger');
select ok(not exists(select 1 from storage.objects
                      where bucket_id = 'clips'
                        and name = '22222222-2222-4222-8222-222222222222/k1.mp4'),
  'a video whose clip row is gone is hidden from a stranger');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"66666666-6666-4666-8666-666666666666","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from storage.objects
                  where bucket_id = 'clips'
                    and name = '11111111-1111-4111-8111-111111111111/k10.mp4'),
  'the credited filmer can read a private clip''s video');

reset role;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;

select ok(not exists(select 1 from storage.objects
                      where bucket_id = 'clips'
                        and name = '11111111-1111-4111-8111-111111111111/k3.mp4'),
  'signed-out visitors cannot read even a public clip''s video');

reset role;

select set_config('request.jwt.claims',
  '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}', true);
set local role authenticated;

select ok(exists(select 1 from storage.objects
                  where bucket_id = 'clips'
                    and name = '11111111-1111-4111-8111-111111111111/k10.mp4'),
  'the poster can read their private clip''s video');
select ok(exists(select 1 from storage.objects
                  where bucket_id = 'clips'
                    and name = '11111111-1111-4111-8111-111111111111/orphan.mp4'),
  'the uploader can read their own upload before its clip row exists');

select lives_ok(
  $$insert into storage.objects (bucket_id, name)
    values ('clips', '11111111-1111-4111-8111-111111111111/new.mp4')$$,
  'a user can upload under their own prefix');

select throws_ok(
  $$insert into storage.objects (bucket_id, name)
    values ('clips', '22222222-2222-4222-8222-222222222222/planted.mp4')$$,
  '42501', null, 'nobody can upload under someone else''s prefix');

select results_eq(
  $$with changed as (
      update storage.objects set metadata = '{}'::jsonb
       where bucket_id = 'clips'
         and name = '22222222-2222-4222-8222-222222222222/k1.mp4' returning 1)
    select count(*)::int from changed$$,
  $$values (0)$$, 'nobody can overwrite someone else''s video');

select set_config('storage.allow_delete_query', 'true', true);

select results_eq(
  $$with gone as (
      delete from storage.objects
       where bucket_id = 'clips'
         and name = '22222222-2222-4222-8222-222222222222/k1.mp4' returning 1)
    select count(*)::int from gone$$,
  $$values (0)$$, 'nobody can delete someone else''s video');

select results_eq(
  $$with gone as (
      delete from storage.objects
       where bucket_id = 'clips'
         and name = '11111111-1111-4111-8111-111111111111/orphan.mp4' returning 1)
    select count(*)::int from gone$$,
  $$values (1)$$, 'a user can delete their own video');

reset role;

-- ---------------------------------------------------------------------------
-- Spot deletion
-- ---------------------------------------------------------------------------

delete from public.spots where id = 'c1000000-0000-4000-8000-000000000003';

select is(
  (select spot_id from public.clips where id = 'cc000000-0000-4000-8000-000000000006'),
  null, 'deleting a spot keeps its clips and clears their spot');

select * from finish();
rollback;
