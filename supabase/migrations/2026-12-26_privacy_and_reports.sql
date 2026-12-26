-- ============================================================
-- Make "Who can see my profile" real, stop reports vanishing, and stop Court
-- Board posts from storing where the poster's phone is.
-- Run once in the Supabase SQL editor (Dashboard → SQL → New query).
-- Safe to re-run. Safe for the app version that's live now: it already copes
-- with a profile it can't read, and people whose posts are on screen stay
-- visible.
-- Needs the 2026-11-02 safety migration (privacy_setting, are_friends).
--
-- 1. profiles were readable by every signed-in user, so "Connections only"
--    and "Nobody" only hid a player from Browse.
-- 2. A report was deleted as soon as either person deleted their account, so
--    the evidence went with it.
-- 3. Court Board posts stored the poster's GPS rounded to about 1 km, which
--    other signed-in players could read.
-- ============================================================

-- ------------------------------------------------------------
-- 1. Who can see a profile
-- ------------------------------------------------------------
-- Hidden players (and players who blocked you) stay visible only where the
-- app has to show who they are: a chat, request or hit you share, or
-- something they posted publicly.
create or replace function public.can_see_profile(target uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when auth.uid() is null then false
    when target = auth.uid() then true
    when not exists (
           select 1 from public.blocks b
           where b.blocker_id = target and b.blocked_id = auth.uid()
         )
         and (
           v.visibility = 'everyone'
           or (v.visibility = 'matches' and public.are_friends(auth.uid(), target))
         ) then true
    else
      exists (
        select 1 from public.conversation_participants mine
        join public.conversation_participants theirs using (conversation_id)
        where mine.user_id = auth.uid() and theirs.user_id = target
      )
      or exists (
        select 1 from public.match_requests r
        where (r.from_user = target and r.to_user = auth.uid())
           or (r.from_user = auth.uid() and r.to_user = target)
      )
      or exists (
        select 1 from public.scheduled_hits h
        where (h.proposer_id = target and h.invitee_id = auth.uid())
           or (h.proposer_id = auth.uid() and h.invitee_id = target)
      )
      or exists (select 1 from public.court_posts p where p.author_id = target)
      or exists (select 1 from public.community_posts p where p.author_id = target)
  end
  from (select public.privacy_setting(target, 'profileVisibility', 'everyone') as visibility) v;
$$;

-- Used inside an RLS policy, so signed-in users need it.
revoke all on function public.can_see_profile(uuid) from public, anon;
grant execute on function public.can_see_profile(uuid) to authenticated;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select
  to authenticated using (id = auth.uid() or public.can_see_profile(id));

-- ------------------------------------------------------------
-- 2. Reports outlive the accounts involved
-- ------------------------------------------------------------
-- The reported account's id and name stay on the report; the reporter is
-- forgotten when they delete their account.
alter table public.reports add column if not exists reported_name text;

create or replace function public.keep_reported_name()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.reported_name := (select p.name from public.profiles p where p.id = new.reported_user_id);
  return new;
end; $$;
revoke all on function public.keep_reported_name() from public, anon, authenticated;

drop trigger if exists trg_keep_reported_name on public.reports;
create trigger trg_keep_reported_name before insert on public.reports
  for each row execute function public.keep_reported_name();

alter table public.reports drop constraint if exists reports_reported_user_id_fkey;
alter table public.reports alter column reporter_id drop not null;
alter table public.reports drop constraint if exists reports_reporter_id_fkey;
alter table public.reports add constraint reports_reporter_id_fkey
  foreign key (reporter_id) references public.profiles (id) on delete set null;

-- ------------------------------------------------------------
-- 3. Court Board posts sit at their city's centre
-- ------------------------------------------------------------
-- Profile positions are already city centres (2026-12-12), so another player
-- in the same city supplies the centre. For a city nobody lives in, round to
-- about 10 km. This also covers app versions that still send GPS.
create or replace function public.court_posts_sync_location()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  centre record;
begin
  if new.lat is not null and new.lng is not null then
    select p.lat, p.lng into centre
      from public.profiles p
     where p.city = new.city and p.lat is not null and p.lng is not null
     order by p.created_at
     limit 1;
    if found then
      new.lat := centre.lat;
      new.lng := centre.lng;
    else
      new.lat := round(new.lat::numeric, 1)::double precision;
      new.lng := round(new.lng::numeric, 1)::double precision;
    end if;
    new.location := extensions.st_setsrid(extensions.st_makepoint(new.lng, new.lat), 4326)::extensions.geography;
  end if;
  return new;
end; $$;
revoke all on function public.court_posts_sync_location() from public, anon, authenticated;

-- Runs the trigger above on every existing post.
update public.court_posts set lat = lat, lng = lng where lat is not null and lng is not null;

-- ------------------------------------------------------------
-- Check: all three should be true.
-- ------------------------------------------------------------
select
  exists (select 1 from pg_policies where tablename = 'profiles' and policyname = 'profiles_select'
          and qual like '%can_see_profile%') as profile_setting_enforced,
  not exists (select 1 from pg_constraint where conname = 'reports_reported_user_id_fkey') as reports_kept,
  not exists (
    select 1 from public.court_posts c
    where c.lat is not null
      and not exists (select 1 from public.profiles p where p.city = c.city and p.lat = c.lat and p.lng = c.lng)
      and c.lat::numeric <> round(c.lat::numeric, 1)
  ) as post_locations_cleaned;
