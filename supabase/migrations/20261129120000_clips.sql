-- Posted clips, a filmer's portfolio, and the reads behind filmer tags.
--
-- The canvas's Post Clip screen tags a spot, picks Public/Private, and has a
-- "Filmer credit" toggle that "Links viewers to book them". ProProfileScreen
-- lists WORKS AT (spots) and PORTFOLIO (clips). Until now the only filmer
-- media was the two private application files on filmer_profiles; this is
-- the schema for footage people actually post.
--
-- Decisions (Alex, 2026-11-29):
--   - A filmer's own clips and skaters' clips crediting them both count
--     toward a spot's filmer tags.
--   - The spot is a picked spot id. No GPS or address matching.
--   - Only public clips add a tag.

create type public.clip_visibility as enum ('public', 'private');

-- ---------------------------------------------------------------------------
-- clips
-- ---------------------------------------------------------------------------

create table public.clips (
  id                 uuid primary key default gen_random_uuid(),
  poster_id          uuid not null references public.profiles(id) on delete cascade,
  -- Equals poster_id when a filmer posts their own clip; the credited filmer
  -- when a skater posts one. Null when nobody is credited. A deleted filmer's
  -- credit is cleared rather than taking the skater's clip down with them.
  credited_filmer_id uuid references public.profiles(id) on delete set null,
  spot_id            uuid references public.spots(id) on delete set null,
  -- Object path in the `clips` bucket. It has to sit under the poster's own
  -- {user_id}/ prefix and be unique: the bucket's read policy is keyed on
  -- this path, so a row pointing at someone else's object would publish
  -- footage its owner never posted.
  video_path         text not null unique,
  caption            text,
  visibility         public.clip_visibility not null default 'public',
  created_at         timestamptz not null default now(),
  constraint clips_video_path_under_poster_prefix
    check (split_part(video_path, '/', 1) = poster_id::text
           and split_part(video_path, '/', 2) <> '')
);

create index clips_poster_id_idx          on public.clips (poster_id, created_at desc);
create index clips_credited_filmer_id_idx on public.clips (credited_filmer_id);
create index clips_spot_id_idx            on public.clips (spot_id);

-- A credit is a booking link, so it may only name someone who can be booked
-- right now. Checked when the credit is set, not forever after: a filmer who
-- is paused later keeps the credit on clips posted while they were live, and
-- the poster can still edit those clips. Being a trigger rather than a
-- policy, it also holds for service role.
create or replace function public.enforce_clip_credit()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.credited_filmer_id is not null
     and (tg_op = 'INSERT' or new.credited_filmer_id is distinct from old.credited_filmer_id)
     and not public.has_capability(new.credited_filmer_id, 'filmer') then
    raise exception 'a clip can only credit an active filmer' using errcode = '22023';
  end if;
  return new;
end;
$$;

create trigger clips_enforce_credit
  before insert or update of credited_filmer_id on public.clips
  for each row execute function public.enforce_clip_credit();

-- The poster may only tag a spot they can see. A trigger, not part of the
-- insert/update policy, so it runs only when spot_id is actually set: as a
-- policy it would also lock the poster out of editing a clip's caption once
-- the spot's owner made the spot private. Security invoker on purpose -- the
-- lookup goes through the caller's own spots RLS, which is the whole check.
-- Postgres and service role bypass RLS, so they can tag any spot.
create or replace function public.enforce_clip_spot_visible()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.spot_id is not null
     and (tg_op = 'INSERT' or new.spot_id is distinct from old.spot_id)
     and not exists (select 1 from public.spots s where s.id = new.spot_id) then
    raise exception 'no visible spot with that id' using errcode = '42501';
  end if;
  return new;
end;
$$;

create trigger clips_enforce_spot_visible
  before insert or update of spot_id on public.clips
  for each row execute function public.enforce_clip_spot_visible();

alter table public.clips enable row level security;

-- Public clips are for signed-in users, like profiles; there is no anon
-- policy. A private clip is shared between the two people it is about.
create policy "public clips are readable; private only by poster and credited filmer"
  on public.clips for select to authenticated
  using (visibility = 'public'
         or poster_id = auth.uid()
         or credited_filmer_id = auth.uid());

create policy "users post clips as themselves"
  on public.clips for insert to authenticated
  with check (poster_id = auth.uid());

create policy "posters edit their clips"
  on public.clips for update to authenticated
  using (poster_id = auth.uid()) with check (poster_id = auth.uid());

create policy "posters delete their clips"
  on public.clips for delete to authenticated
  using (poster_id = auth.uid());

-- RLS restricts rows, not columns (see 20261124120003_roles_rls.sql). The
-- poster may change what the clip says and where it shows; who posted it,
-- who is credited, and which video it is are fixed at insert.
revoke update on public.clips from authenticated;
grant update (caption, spot_id, visibility) on public.clips to authenticated;

-- ---------------------------------------------------------------------------
-- Portfolio
-- ---------------------------------------------------------------------------

-- The clips a filmer chooses to feature, in their order. A clip can be in
-- the portfolio of its credited filmer only, and only while public.
create table public.filmer_portfolio_clips (
  filmer_id  uuid not null references public.profiles(id) on delete cascade,
  clip_id    uuid not null references public.clips(id) on delete cascade,
  position   integer not null check (position >= 0),
  created_at timestamptz not null default now(),
  primary key (filmer_id, clip_id),
  -- Deferrable so it is checked at the end of the statement rather than row
  -- by row: a reorder can swap positions in one request (one PostgREST
  -- upsert) without tripping over a transient duplicate.
  constraint filmer_portfolio_clips_filmer_position_key
    unique (filmer_id, position) deferrable initially immediate
);

create index filmer_portfolio_clips_clip_id_idx on public.filmer_portfolio_clips (clip_id);

-- Keeps "only public clips, only the credited filmer's" true when the clip
-- changes underneath the portfolio: the poster making it private, or a
-- privileged re-credit. Security definer because the poster has no right to
-- touch the filmer's portfolio rows directly.
create or replace function public.drop_clip_from_ineligible_portfolios()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.filmer_portfolio_clips fpc
   where fpc.clip_id = new.id
     and (new.visibility <> 'public'
          or fpc.filmer_id is distinct from new.credited_filmer_id);
  return null;
end;
$$;

create trigger clips_drop_from_ineligible_portfolios
  after update of visibility, credited_filmer_id on public.clips
  for each row
  when (new.visibility is distinct from old.visibility
        or new.credited_filmer_id is distinct from old.credited_filmer_id)
  execute function public.drop_clip_from_ineligible_portfolios();

alter table public.filmer_portfolio_clips enable row level security;

-- Public by construction (only public clips get in), like filmer_profiles.
create policy "portfolios are readable by authenticated users"
  on public.filmer_portfolio_clips for select to authenticated using (true);

-- The subquery runs under the filmer's own clips RLS, which already lets them
-- see clips they're credited on.
create policy "filmers add public clips they are credited on"
  on public.filmer_portfolio_clips for insert to authenticated
  with check (
    filmer_id = auth.uid()
    and exists (
      select 1 from public.clips c
       where c.id = filmer_portfolio_clips.clip_id
         and c.credited_filmer_id = auth.uid()
         and c.visibility = 'public'
    )
  );

create policy "filmers reorder their portfolio"
  on public.filmer_portfolio_clips for update to authenticated
  using (filmer_id = auth.uid()) with check (filmer_id = auth.uid());

create policy "filmers remove clips from their portfolio"
  on public.filmer_portfolio_clips for delete to authenticated
  using (filmer_id = auth.uid());

-- Reorder only: repointing an entry at another clip would skip the insert
-- policy's credit and visibility check.
revoke update on public.filmer_portfolio_clips from authenticated;
grant update (position) on public.filmer_portfolio_clips to authenticated;

-- ---------------------------------------------------------------------------
-- Storage: the clips bucket
-- ---------------------------------------------------------------------------

-- Private, with visibility checked at read time, for the same reason
-- spot-photos is (20261118155808_storage.sql): flipping Public/Private must
-- not mean moving the object between buckets. Same types and 500 MB limit
-- as filmer-portfolio. Path convention {user_id}/...; the iOS client
-- lowercases the id to match auth.uid()::text (spot-check-iOS PR #6).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('clips', 'clips', false, 524288000,
        array['video/mp4', 'video/quicktime', 'video/x-m4v'])
on conflict (id) do nothing;

-- Security invoker, unlike can_read_spot_photo: the lookup runs under the
-- reader's own clips RLS, so the video's visibility rule *is* the clip
-- row's rule, with no second copy to drift out of sync.
create or replace function public.can_read_clip_video(p_object_name text)
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select exists (select 1 from public.clips c where c.video_path = p_object_name);
$$;

-- The uploader can also read their own prefix, so the app can preview or
-- retry an upload before the clip row that publishes it exists.
create policy "clip videos follow clip visibility"
  on storage.objects for select to authenticated
  using (
    bucket_id = 'clips'
    and (public.can_read_clip_video(name)
         or (storage.foldername(name))[1] = auth.uid()::text)
  );

create policy "users upload clip videos under their own prefix"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'clips'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "users update their own clip videos"
  on storage.objects for update to authenticated
  using (
    bucket_id = 'clips'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy "users delete their own clip videos"
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'clips'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- ---------------------------------------------------------------------------
-- Reads for filmer tags and WORKS AT
-- ---------------------------------------------------------------------------

-- The filmers to tag on a spot's details: live, still holding an active
-- filmer capability, and credited on at least one public clip there. Live is
-- went_live_at set and not paused; the capability check also drops a filmer
-- Spot Check revoked without pausing, since a tag is a link to book them.
-- Security invoker so the spot's own RLS applies: a private spot returns
-- nothing to anyone but its owner.
create or replace function public.spot_filmers(p_spot_id uuid)
returns table (
  filmer_id  uuid,
  username   text,
  first_name text,
  last_name  text,
  avatar_url text,
  clip_count integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  select p.id, p.username, p.first_name, p.last_name, p.avatar_url,
         count(*)::integer as clip_count
    from public.spots s
    join public.clips c
      on c.spot_id = s.id and c.visibility = 'public'
    join public.filmer_profiles fp
      on fp.user_id = c.credited_filmer_id
     and fp.went_live_at is not null
     and fp.paused_at is null
    join public.profile_capabilities pc
      on pc.user_id = c.credited_filmer_id
     and pc.capability = 'filmer'
     and pc.status = 'active'
    join public.profiles p
      on p.id = c.credited_filmer_id
   where s.id = p_spot_id
   group by p.id
   order by clip_count desc, p.username;
$$;

-- A filmer's WORKS AT: the spots the caller can see where that filmer has
-- public credited clips. Security invoker, so another user's private spot is
-- simply absent.
create or replace function public.filmer_spots(p_filmer_id uuid)
returns table (
  id         uuid,
  name       text,
  city       text,
  clip_count integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  select s.id, s.name, s.city, count(*)::integer as clip_count
    from public.clips c
    join public.spots s on s.id = c.spot_id
   where c.credited_filmer_id = p_filmer_id
     and c.visibility = 'public'
   group by s.id
   order by clip_count desc, s.name;
$$;

-- Clips are for signed-in users, so are their aggregates. Supabase's default
-- privileges grant new functions to anon explicitly, hence the named revoke.
revoke all on function public.spot_filmers(uuid) from public, anon;
revoke all on function public.filmer_spots(uuid) from public, anon;
grant execute on function public.spot_filmers(uuid) to authenticated;
grant execute on function public.filmer_spots(uuid) to authenticated;
