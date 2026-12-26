-- ============================================================================
-- Hit — complete Supabase schema (tennis + pickleball matching app)
-- ----------------------------------------------------------------------------
-- Run this ENTIRE file once in the Supabase SQL editor
--   (Dashboard → SQL Editor → New query → paste → Run)
-- or via the CLI:  supabase db push   /   psql "$DATABASE_URL" -f schema.sql
--
-- It is idempotent: safe to re-run. It provisions every table the current app
-- uses, enables PostGIS for distance search, turns on Row Level Security with
-- per-user policies, wires triggers (profile bootstrap, friendships on accept,
-- notifications, denormalised counts) and creates the media storage bucket.
--
-- After this file, run every file in supabase/migrations/ in date order. Later
-- features and the safety rules (blocking, privacy, guards) live there.
-- ============================================================================

-- ============================================================
-- Extensions
-- ============================================================
create extension if not exists "uuid-ossp" with schema extensions;
create extension if not exists postgis     with schema extensions;

-- ============================================================
-- Helper: updated_at touch trigger
-- ============================================================
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end; $$;

-- ============================================================
-- profiles  (1:1 with auth.users)
-- ============================================================
create table if not exists public.profiles (
  id                     uuid primary key references auth.users (id) on delete cascade,
  email                  text,
  name                   text,
  username               text unique,
  phone                  text,
  age                    int,
  avatar                 text,   -- public URL
  cover                  text,   -- public URL
  photos                 text[]  default '{}',   -- gallery (max 6, enforced client-side)
  city                   text,
  lat                    double precision,
  lng                    double precision,
  location               extensions.geography(Point, 4326),  -- derived from lat/lng
  hand                   text default 'Right' check (hand in ('Right','Left')),
  bio                    text,
  availability           text[] default '{}',
  is_community           boolean default false,
  community_type         text,   -- 'Club' | 'Park' | 'Group' (community accounts)
  verified               boolean default false,
  friends_visibility     text default 'everyone' check (friends_visibility in ('everyone','friends','me')),
  communities_visibility text default 'everyone' check (communities_visibility in ('everyone','friends','me')),
  show_in_browse         boolean default true,
  created_at             timestamptz default now(),
  updated_at             timestamptz default now()
);

-- Keep the PostGIS point in sync with lat/lng on write. Coordinates are
-- rounded to 2 decimals (~1 km) so distance search can't pinpoint a home.
create or replace function public.profiles_sync_location()
returns trigger language plpgsql as $$
begin
  if new.lat is not null and new.lng is not null then
    new.lat = round(new.lat::numeric, 2)::double precision;
    new.lng = round(new.lng::numeric, 2)::double precision;
    new.location = extensions.st_setsrid(extensions.st_makepoint(new.lng, new.lat), 4326)::extensions.geography;
  end if;
  return new;
end; $$;

drop trigger if exists trg_profiles_location on public.profiles;
create trigger trg_profiles_location before insert or update of lat, lng
  on public.profiles for each row execute function public.profiles_sync_location();

drop trigger if exists trg_profiles_updated on public.profiles;
create trigger trg_profiles_updated before update
  on public.profiles for each row execute function public.touch_updated_at();

create index if not exists idx_profiles_location on public.profiles using gist (location);

-- ============================================================
-- player_sports  (per-user, per-sport rating + style)
-- ============================================================
create table if not exists public.player_sports (
  id        uuid primary key default uuid_generate_v4(),
  user_id   uuid not null references public.profiles (id) on delete cascade,
  sport     text not null check (sport in ('tennis','pickleball')),
  rating    numeric(4,1),   -- self-reported Skill Level (tennis 2.0–7.0, pickleball 2.0–5.5); null = not set
  style     text,
  created_at timestamptz default now(),
  unique (user_id, sport)
);
create index if not exists idx_player_sports_user on public.player_sports (user_id);
create index if not exists idx_player_sports_sport on public.player_sports (sport);

-- ============================================================
-- user_settings  (privacy + notification prefs, per user)
-- mirrors the app's SettingsContext shape exactly
-- ============================================================
create table if not exists public.user_settings (
  user_id       uuid primary key references public.profiles (id) on delete cascade,
  privacy       jsonb default '{"profileVisibility":"everyone","whoCanMessage":"everyone","hideAge":false,"hideDistance":false,"showInBrowse":true}'::jsonb,
  notifications jsonb default '{"push":true,"matchRequests":true,"messages":true,"communityPosts":true,"courtBoardReplies":true,"appUpdates":true}'::jsonb,
  account       jsonb default '{}'::jsonb,
  push_token    text,
  updated_at    timestamptz default now()
);
drop trigger if exists trg_user_settings_updated on public.user_settings;
create trigger trg_user_settings_updated before update
  on public.user_settings for each row execute function public.touch_updated_at();

-- ============================================================
-- blocks
-- ============================================================
create table if not exists public.blocks (
  id          uuid primary key default uuid_generate_v4(),
  blocker_id  uuid not null references public.profiles (id) on delete cascade,
  blocked_id  uuid not null references public.profiles (id) on delete cascade,
  created_at  timestamptz default now(),
  unique (blocker_id, blocked_id)
);
create index if not exists idx_blocks_blocker on public.blocks (blocker_id);

-- ============================================================
-- reports  (players, posts, communities)
-- ============================================================
create table if not exists public.reports (
  id                   uuid primary key default uuid_generate_v4(),
  reporter_id          uuid not null references public.profiles (id) on delete cascade,
  reported_user_id     uuid references public.profiles (id) on delete cascade,
  reported_post_id     uuid,
  reported_community_id uuid,
  reason               text not null,
  details              text,
  status               text default 'open' check (status in ('open','reviewed','dismissed')),
  created_at           timestamptz default now()
);

-- ============================================================
-- match_requests  +  friendships
-- ============================================================
create table if not exists public.match_requests (
  id          uuid primary key default uuid_generate_v4(),
  from_user   uuid not null references public.profiles (id) on delete cascade,
  to_user     uuid not null references public.profiles (id) on delete cascade,
  message     text,
  sport       text check (sport in ('tennis','pickleball')),
  status      text default 'pending' check (status in ('pending','accepted','declined')),
  created_at  timestamptz default now(),
  updated_at  timestamptz default now(),
  unique (from_user, to_user)
);
create index if not exists idx_match_requests_to on public.match_requests (to_user, status);
create index if not exists idx_match_requests_from on public.match_requests (from_user, status);
drop trigger if exists trg_match_requests_updated on public.match_requests;
create trigger trg_match_requests_updated before update
  on public.match_requests for each row execute function public.touch_updated_at();

-- A friendship is a single canonical row (user_a < user_b) so it's symmetric.
create table if not exists public.friendships (
  id        uuid primary key default uuid_generate_v4(),
  user_a    uuid not null references public.profiles (id) on delete cascade,
  user_b    uuid not null references public.profiles (id) on delete cascade,
  created_at timestamptz default now(),
  check (user_a < user_b),
  unique (user_a, user_b)
);
create index if not exists idx_friendships_a on public.friendships (user_a);
create index if not exists idx_friendships_b on public.friendships (user_b);

-- ============================================================
-- conversations  +  participants  +  messages  (realtime)
-- ============================================================
create table if not exists public.conversations (
  id          uuid primary key default uuid_generate_v4(),
  sport       text check (sport in ('tennis','pickleball')),
  created_at  timestamptz default now(),
  updated_at  timestamptz default now()
);

create table if not exists public.conversation_participants (
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  user_id         uuid not null references public.profiles (id) on delete cascade,
  last_read_at    timestamptz default now(),
  primary key (conversation_id, user_id)
);
create index if not exists idx_convp_user on public.conversation_participants (user_id);

create table if not exists public.messages (
  id              uuid primary key default uuid_generate_v4(),
  conversation_id uuid not null references public.conversations (id) on delete cascade,
  sender_id       uuid not null references public.profiles (id) on delete cascade,
  body            text not null,
  created_at      timestamptz default now()
);
create index if not exists idx_messages_conv on public.messages (conversation_id, created_at);

-- ============================================================
-- court_posts  +  likes
-- ============================================================
create table if not exists public.court_posts (
  id          uuid primary key default uuid_generate_v4(),
  author_id   uuid not null references public.profiles (id) on delete cascade,
  sport       text not null check (sport in ('tennis','pickleball')),
  court       text,
  city        text,
  lat         double precision,
  lng         double precision,
  location    extensions.geography(Point, 4326),
  when_text   text,
  level       text,
  body        text not null,
  likes       int default 0,
  comments    int default 0,
  created_at  timestamptz default now()
);
create index if not exists idx_court_posts_sport on public.court_posts (sport, created_at desc);
create index if not exists idx_court_posts_location on public.court_posts using gist (location);

-- Posts carry the poster's own location: round to ~1 km like profiles.
create or replace function public.court_posts_sync_location()
returns trigger language plpgsql as $$
begin
  if new.lat is not null and new.lng is not null then
    new.lat = round(new.lat::numeric, 2)::double precision;
    new.lng = round(new.lng::numeric, 2)::double precision;
    new.location = extensions.st_setsrid(extensions.st_makepoint(new.lng, new.lat), 4326)::extensions.geography;
  end if;
  return new;
end; $$;
drop trigger if exists trg_court_posts_location on public.court_posts;
create trigger trg_court_posts_location before insert or update of lat, lng
  on public.court_posts for each row execute function public.court_posts_sync_location();

create table if not exists public.court_post_likes (
  post_id  uuid not null references public.court_posts (id) on delete cascade,
  user_id  uuid not null references public.profiles (id) on delete cascade,
  primary key (post_id, user_id)
);

-- ============================================================
-- communities  +  members  +  posts  +  likes
-- ============================================================
create table if not exists public.communities (
  id           uuid primary key default uuid_generate_v4(),
  owner_id     uuid references public.profiles (id) on delete set null,
  name         text not null,
  photo        text,
  cover        text,
  description  text,
  city         text,
  lat          double precision,
  lng          double precision,
  location     extensions.geography(Point, 4326),
  sports       text[] default '{}',
  member_count int default 0,
  created_at   timestamptz default now()
);
create index if not exists idx_communities_location on public.communities using gist (location);

create or replace function public.communities_sync_location()
returns trigger language plpgsql as $$
begin
  if new.lat is not null and new.lng is not null then
    new.location = extensions.st_setsrid(extensions.st_makepoint(new.lng, new.lat), 4326)::extensions.geography;
  end if;
  return new;
end; $$;
drop trigger if exists trg_communities_location on public.communities;
create trigger trg_communities_location before insert or update of lat, lng
  on public.communities for each row execute function public.communities_sync_location();

create table if not exists public.community_members (
  community_id uuid not null references public.communities (id) on delete cascade,
  user_id      uuid not null references public.profiles (id) on delete cascade,
  role         text default 'member' check (role in ('member','admin','owner')),
  joined_at    timestamptz default now(),
  primary key (community_id, user_id)
);
create index if not exists idx_community_members_user on public.community_members (user_id);

create table if not exists public.community_posts (
  id           uuid primary key default uuid_generate_v4(),
  community_id uuid not null references public.communities (id) on delete cascade,
  author_id    uuid references public.profiles (id) on delete set null,
  author_type  text default 'player' check (author_type in ('player','community')),
  body         text not null,
  pinned       boolean default false,
  likes        int default 0,
  created_at   timestamptz default now()
);
create index if not exists idx_community_posts_comm on public.community_posts (community_id, created_at desc);

create table if not exists public.community_post_likes (
  post_id  uuid not null references public.community_posts (id) on delete cascade,
  user_id  uuid not null references public.profiles (id) on delete cascade,
  primary key (post_id, user_id)
);

-- ============================================================
-- scheduled_hits
-- ============================================================
create table if not exists public.scheduled_hits (
  id           uuid primary key default uuid_generate_v4(),
  proposer_id  uuid not null references public.profiles (id) on delete cascade,
  invitee_id   uuid not null references public.profiles (id) on delete cascade,
  sport        text check (sport in ('tennis','pickleball')),
  court        text,
  city         text,
  scheduled_at timestamptz,
  note         text,
  status       text default 'proposed' check (status in ('proposed','accepted','declined','cancelled')),
  created_at   timestamptz default now(),
  updated_at   timestamptz default now()
);
create index if not exists idx_scheduled_hits_invitee on public.scheduled_hits (invitee_id, status);
create index if not exists idx_scheduled_hits_proposer on public.scheduled_hits (proposer_id, status);
drop trigger if exists trg_scheduled_hits_updated on public.scheduled_hits;
create trigger trg_scheduled_hits_updated before update
  on public.scheduled_hits for each row execute function public.touch_updated_at();

-- ============================================================
-- notifications
-- ============================================================
create table if not exists public.notifications (
  id          uuid primary key default uuid_generate_v4(),
  user_id     uuid not null references public.profiles (id) on delete cascade,  -- recipient
  actor_id    uuid references public.profiles (id) on delete cascade,           -- who triggered it
  type        text not null,    -- 'request' | 'message' | 'match' | 'like' | 'community' | 'system'
  body        text,
  data        jsonb default '{}'::jsonb,
  read        boolean default false,
  created_at  timestamptz default now()
);
create index if not exists idx_notifications_user on public.notifications (user_id, read, created_at desc);

-- ============================================================
-- TRIGGERS — bootstrap, friendships, notifications, counts
-- ============================================================

-- New auth user → create profile shell + default settings.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email)
    values (new.id, new.email)
    on conflict (id) do nothing;
  insert into public.user_settings (user_id)
    values (new.id)
    on conflict (user_id) do nothing;
  return new;
end; $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Match request created → notify recipient.
create or replace function public.on_match_request_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, actor_id, type, body, data)
    values (new.to_user, new.from_user, 'request', 'sent you a match request',
            jsonb_build_object('requestId', new.id));
  return new;
end; $$;
drop trigger if exists trg_match_request_insert on public.match_requests;
create trigger trg_match_request_insert after insert on public.match_requests
  for each row execute function public.on_match_request_insert();

-- Match request accepted → create friendship + notify requester.
create or replace function public.on_match_request_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare a uuid; b uuid;
begin
  if new.status = 'accepted' and old.status <> 'accepted' then
    a := least(new.from_user, new.to_user);
    b := greatest(new.from_user, new.to_user);
    insert into public.friendships (user_a, user_b) values (a, b)
      on conflict (user_a, user_b) do nothing;
    insert into public.notifications (user_id, actor_id, type, body, data)
      values (new.from_user, new.to_user, 'match', 'accepted your match request',
              jsonb_build_object('requestId', new.id));
  end if;
  return new;
end; $$;
drop trigger if exists trg_match_request_update on public.match_requests;
create trigger trg_match_request_update after update on public.match_requests
  for each row execute function public.on_match_request_update();

-- Message inserted → bump conversation, notify the other participant(s).
create or replace function public.on_message_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.conversations set updated_at = now() where id = new.conversation_id;
  insert into public.notifications (user_id, actor_id, type, body, data)
    select cp.user_id, new.sender_id, 'message', 'sent you a message',
           jsonb_build_object('conversationId', new.conversation_id)
    from public.conversation_participants cp
    where cp.conversation_id = new.conversation_id
      and cp.user_id <> new.sender_id;
  return new;
end; $$;
drop trigger if exists trg_message_insert on public.messages;
create trigger trg_message_insert after insert on public.messages
  for each row execute function public.on_message_insert();

-- Community membership count maintenance.
create or replace function public.sync_community_count()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.communities set member_count = member_count + 1 where id = new.community_id;
  elsif tg_op = 'DELETE' then
    update public.communities set member_count = greatest(member_count - 1, 0) where id = old.community_id;
  end if;
  return null;
end; $$;
drop trigger if exists trg_community_member_count on public.community_members;
create trigger trg_community_member_count after insert or delete on public.community_members
  for each row execute function public.sync_community_count();

-- Court-post like count maintenance.
create or replace function public.sync_court_like_count()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.court_posts set likes = likes + 1 where id = new.post_id;
  elsif tg_op = 'DELETE' then
    update public.court_posts set likes = greatest(likes - 1, 0) where id = old.post_id;
  end if;
  return null;
end; $$;
drop trigger if exists trg_court_like_count on public.court_post_likes;
create trigger trg_court_like_count after insert or delete on public.court_post_likes
  for each row execute function public.sync_court_like_count();

-- Community-post like count maintenance.
create or replace function public.sync_comm_post_like_count()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.community_posts set likes = likes + 1 where id = new.post_id;
  elsif tg_op = 'DELETE' then
    update public.community_posts set likes = greatest(likes - 1, 0) where id = old.post_id;
  end if;
  return null;
end; $$;
drop trigger if exists trg_comm_post_like_count on public.community_post_likes;
create trigger trg_comm_post_like_count after insert or delete on public.community_post_likes
  for each row execute function public.sync_comm_post_like_count();

-- ============================================================
-- RPC: browse_players — PostGIS distance + sport + rating filter
-- Returns players within `radius_mi` of (in_lat,in_lng) who play `in_sport`,
-- excluding the caller, anyone the caller has blocked, anyone blocking the
-- caller, and anyone with show_in_browse = false.
-- ============================================================
create or replace function public.browse_players(
  in_sport   text,
  in_lat     double precision,
  in_lng     double precision,
  radius_mi  double precision default 25,
  min_rating double precision default null,
  max_rating double precision default null,
  include_nr boolean default true
)
returns table (
  id uuid, name text, username text, age int, avatar text, cover text,
  photos text[], city text, hand text, bio text, availability text[],
  verified boolean, distance_mi double precision,
  rating numeric, style text
)
language sql stable security definer set search_path = public, extensions as $$
  with me as (select auth.uid() as uid)
  select p.id, p.name, p.username, p.age, p.avatar, p.cover, p.photos,
         p.city, p.hand, p.bio, p.availability, p.verified,
         case when p.location is not null and in_lat is not null and in_lng is not null
              then st_distance(p.location,
                     st_setsrid(st_makepoint(in_lng, in_lat),4326)::geography) / 1609.34
              else null end as distance_mi,
         ps.rating, ps.style
  from public.profiles p
  join public.player_sports ps on ps.user_id = p.id and ps.sport = in_sport
  cross join me
  where p.id <> me.uid
    and coalesce(p.show_in_browse, true) = true
    and coalesce(p.is_community, false) = false
    and not exists (select 1 from public.blocks b
                    where (b.blocker_id = me.uid and b.blocked_id = p.id)
                       or (b.blocker_id = p.id and b.blocked_id = me.uid))
    and (
      -- Searcher has no coordinates yet → can't filter by distance, show everyone.
      in_lat is null or in_lng is null
      -- Otherwise enforce a STRICT radius (Hinge/Tinder style): the candidate
      -- must have a known location AND be within the radius. Players without a
      -- location are deliberately NOT returned here — that prevents a far-away
      -- account (e.g. Boston) showing up for a searcher in California.
      or (p.location is not null
          and st_dwithin(p.location, st_setsrid(st_makepoint(in_lng, in_lat),4326)::geography, radius_mi * 1609.34))
    )
    and (
      (ps.rating is null and include_nr)
      or (min_rating is null and max_rating is null)
      or (ps.rating is not null
          and (min_rating is null or ps.rating >= min_rating)
          and (max_rating is null or ps.rating <= max_rating))
    )
  order by distance_mi nulls last
  limit 200;
$$;

-- Helper: is the caller a participant of conversation `cid`? SECURITY DEFINER
-- so it bypasses RLS and avoids infinite recursion in the participant policies.
create or replace function public.is_conv_participant(cid uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.conversation_participants
    where conversation_id = cid and user_id = auth.uid()
  );
$$;

-- RPC: start or fetch the 1:1 conversation between the caller and `other`,
-- scoped to a sport. Threads are per (pair, sport): a tennis chat and a
-- pickleball chat with the same person are separate. An older untagged thread
-- is reused and gets tagged on first sport-scoped use.
create or replace function public.get_or_create_conversation(other uuid, in_sport text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare conv uuid; me uuid := auth.uid();
begin
  select c.id into conv
  from public.conversations c
  join public.conversation_participants cp1 on cp1.conversation_id = c.id and cp1.user_id = me
  join public.conversation_participants cp2 on cp2.conversation_id = c.id and cp2.user_id = other
  where in_sport is null or c.sport is null or c.sport = in_sport
  order by (c.sport is not distinct from in_sport) desc  -- prefer an exact sport match
  limit 1;

  if conv is null then
    insert into public.conversations (sport) values (in_sport) returning id into conv;
    insert into public.conversation_participants (conversation_id, user_id)
      values (conv, me), (conv, other);
  elsif in_sport is not null then
    update public.conversations set sport = in_sport where id = conv and sport is null;
  end if;
  return conv;
end; $$;

-- ============================================================
-- ROW LEVEL SECURITY
-- ============================================================
alter table public.profiles                  enable row level security;
alter table public.player_sports             enable row level security;
alter table public.user_settings             enable row level security;
alter table public.blocks                    enable row level security;
alter table public.reports                   enable row level security;
alter table public.match_requests            enable row level security;
alter table public.friendships               enable row level security;
alter table public.conversations             enable row level security;
alter table public.conversation_participants enable row level security;
alter table public.messages                  enable row level security;
alter table public.court_posts               enable row level security;
alter table public.court_post_likes          enable row level security;
alter table public.communities               enable row level security;
alter table public.community_members         enable row level security;
alter table public.community_posts           enable row level security;
alter table public.community_post_likes      enable row level security;
alter table public.scheduled_hits            enable row level security;
alter table public.notifications             enable row level security;

-- ---- profiles ----
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select
  to authenticated using (true);
drop policy if exists profiles_insert on public.profiles;
create policy profiles_insert on public.profiles for insert
  to authenticated with check (id = auth.uid());
drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles for update
  to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- ---- player_sports ----
drop policy if exists ps_select on public.player_sports;
create policy ps_select on public.player_sports for select to authenticated using (true);
drop policy if exists ps_write on public.player_sports;
create policy ps_write on public.player_sports for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- user_settings ----
drop policy if exists us_all on public.user_settings;
create policy us_all on public.user_settings for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- blocks ----
drop policy if exists blocks_all on public.blocks;
create policy blocks_all on public.blocks for all to authenticated
  using (blocker_id = auth.uid()) with check (blocker_id = auth.uid());

-- ---- reports ----
drop policy if exists reports_insert on public.reports;
create policy reports_insert on public.reports for insert to authenticated
  with check (reporter_id = auth.uid());
drop policy if exists reports_select on public.reports;
create policy reports_select on public.reports for select to authenticated
  using (reporter_id = auth.uid());

-- ---- match_requests ----
drop policy if exists mr_select on public.match_requests;
create policy mr_select on public.match_requests for select to authenticated
  using (from_user = auth.uid() or to_user = auth.uid());
drop policy if exists mr_insert on public.match_requests;
create policy mr_insert on public.match_requests for insert to authenticated
  with check (from_user = auth.uid());
drop policy if exists mr_update on public.match_requests;
create policy mr_update on public.match_requests for update to authenticated
  using (from_user = auth.uid() or to_user = auth.uid());

-- ---- friendships ----
drop policy if exists fr_select on public.friendships;
create policy fr_select on public.friendships for select to authenticated
  using (user_a = auth.uid() or user_b = auth.uid());
-- (friendships are created by the accept trigger; no direct client insert)

-- ---- conversations ----
drop policy if exists conv_select on public.conversations;
create policy conv_select on public.conversations for select to authenticated
  using (public.is_conv_participant(id));

-- ---- conversation_participants ----
-- Uses the SECURITY DEFINER helper to avoid recursive RLS evaluation.
drop policy if exists convp_select on public.conversation_participants;
create policy convp_select on public.conversation_participants for select to authenticated
  using (public.is_conv_participant(conversation_id));
drop policy if exists convp_update on public.conversation_participants;
create policy convp_update on public.conversation_participants for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- messages ----
drop policy if exists msg_select on public.messages;
create policy msg_select on public.messages for select to authenticated
  using (public.is_conv_participant(conversation_id));
drop policy if exists msg_insert on public.messages;
create policy msg_insert on public.messages for insert to authenticated
  with check (sender_id = auth.uid() and public.is_conv_participant(conversation_id));

-- ---- court_posts ----
drop policy if exists cp_select on public.court_posts;
create policy cp_select on public.court_posts for select to authenticated
  using (not exists (select 1 from public.blocks b
                     where (b.blocker_id = auth.uid() and b.blocked_id = author_id)
                        or (b.blocker_id = author_id and b.blocked_id = auth.uid())));
drop policy if exists cp_write on public.court_posts;
create policy cp_write on public.court_posts for all to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());

-- ---- court_post_likes ----
drop policy if exists cpl_select on public.court_post_likes;
create policy cpl_select on public.court_post_likes for select to authenticated using (true);
drop policy if exists cpl_write on public.court_post_likes;
create policy cpl_write on public.court_post_likes for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- communities ----
drop policy if exists comm_select on public.communities;
create policy comm_select on public.communities for select to authenticated using (true);
drop policy if exists comm_write on public.communities;
create policy comm_write on public.communities for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

-- ---- community_members ----
drop policy if exists cm_select on public.community_members;
create policy cm_select on public.community_members for select to authenticated using (true);
drop policy if exists cm_write on public.community_members;
create policy cm_write on public.community_members for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- community_posts ----
drop policy if exists comp_select on public.community_posts;
create policy comp_select on public.community_posts for select to authenticated using (true);
drop policy if exists comp_insert on public.community_posts;
create policy comp_insert on public.community_posts for insert to authenticated
  with check (author_id = auth.uid());
drop policy if exists comp_update on public.community_posts;
create policy comp_update on public.community_posts for update to authenticated
  using (author_id = auth.uid()) with check (author_id = auth.uid());
drop policy if exists comp_delete on public.community_posts;
create policy comp_delete on public.community_posts for delete to authenticated
  using (author_id = auth.uid());

-- ---- community_post_likes ----
drop policy if exists compl_select on public.community_post_likes;
create policy compl_select on public.community_post_likes for select to authenticated using (true);
drop policy if exists compl_write on public.community_post_likes;
create policy compl_write on public.community_post_likes for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---- scheduled_hits ----
drop policy if exists sh_select on public.scheduled_hits;
create policy sh_select on public.scheduled_hits for select to authenticated
  using (proposer_id = auth.uid() or invitee_id = auth.uid());
drop policy if exists sh_insert on public.scheduled_hits;
create policy sh_insert on public.scheduled_hits for insert to authenticated
  with check (proposer_id = auth.uid());
drop policy if exists sh_update on public.scheduled_hits;
create policy sh_update on public.scheduled_hits for update to authenticated
  using (proposer_id = auth.uid() or invitee_id = auth.uid());

-- ---- notifications ----
drop policy if exists notif_select on public.notifications;
create policy notif_select on public.notifications for select to authenticated
  using (user_id = auth.uid());
drop policy if exists notif_update on public.notifications;
create policy notif_update on public.notifications for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
-- (notifications are written by SECURITY DEFINER triggers, not directly by clients)

-- ============================================================
-- REALTIME — broadcast inserts/updates for live messaging & boards
-- ============================================================
do $$
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
end $$;

do $$
declare t text;
begin
  foreach t in array array['messages','match_requests','notifications','court_posts','community_posts','scheduled_hits']
  loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t
    ) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- ============================================================
-- STORAGE — public "media" bucket for avatars / covers / gallery.
-- Each user can write only inside a folder named with their own uid.
-- ============================================================
insert into storage.buckets (id, name, public)
  values ('media', 'media', true)
  on conflict (id) do nothing;

drop policy if exists media_read on storage.objects;
create policy media_read on storage.objects for select
  using (bucket_id = 'media');

drop policy if exists media_insert on storage.objects;
create policy media_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists media_update on storage.objects;
create policy media_update on storage.objects for update to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists media_delete on storage.objects;
create policy media_delete on storage.objects for delete to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);

-- >>> mirror of supabase/migrations/2026-12-12_growth_and_engagement.sql
-- (Kept identical to the migration. On a fresh database it is re-applied
-- by that migration after the earlier ones, so the final state is the same.)
-- ============================================================
-- 2026-12-12  Growth: "new player near you" alerts, rescuing unanswered
-- play requests, and private "last seen" tracking.
--
-- Run after every earlier migration (it relies on is_blocked_between,
-- privacy_setting, send_expo_push and profile_private). Safe to re-run.
--
-- Safe for the live 1.0.2 app: it only ADDS a table, columns, functions
-- and triggers. Nothing the app already reads or writes changes shape, no
-- permission is taken away, and the new notification types fall back to
-- the generic icon in older builds.
-- ============================================================


-- ------------------------------------------------------------
-- 1. "New player near you"
-- When a new player finishes sign-up (name + location, not a community,
-- at least one sport), tell players within ~25 km who share a sport:
-- one in-app notification + one push. Each person gets at most one of
-- these a day, and each new player is announced only once.
-- ------------------------------------------------------------

-- Who has already been announced. Internal only: RLS on, no policies, so
-- the app can't read or write it.
create table if not exists public.new_player_announcements (
  user_id      uuid primary key references public.profiles(id) on delete cascade,
  announced_at timestamptz not null default now(),
  recipients   int not null default 0
);
alter table public.new_player_announcements enable row level security;
revoke all on public.new_player_announcements from anon, authenticated;

-- Everyone who signed up on or before 12 Dec 2026 counts as already
-- announced, so only real newcomers trigger alerts (re-running this
-- changes nothing).
insert into public.new_player_announcements (user_id)
select p.id from public.profiles p
where p.created_at < timestamptz '2026-12-13 00:00:00+00'
on conflict (user_id) do nothing;

create or replace function public.announce_new_player(in_user uuid)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  new_name   text;
  new_loc    geography;
  hide_dist  boolean;
  r          record;
  sent       int := 0;
  sport_word text;
  level_txt  text;
  miles_txt  text;
begin
  if exists (select 1 from public.new_player_announcements a where a.user_id = in_user) then
    return;
  end if;

  select left(split_part(trim(p.name), ' ', 1), 24), p.location
    into new_name, new_loc
  from public.profiles p
  where p.id = in_user
    and nullif(trim(p.name), '') is not null
    and p.location is not null
    and not coalesce(p.is_community, false)
    and coalesce(p.show_in_browse, true)
    and p.created_at > now() - interval '30 days';
  if new_loc is null then return; end if;

  -- Only announce people who are open to being found.
  if public.privacy_setting(in_user, 'profileVisibility', 'everyone') <> 'everyone' then return; end if;
  -- Sports are saved just after the profile, so wait for them.
  if not exists (select 1 from public.player_sports s where s.user_id = in_user) then return; end if;

  -- Claim the announcement (exactly once, even if two triggers race).
  insert into public.new_player_announcements (user_id) values (in_user)
  on conflict (user_id) do nothing;
  if not found then return; end if;

  hide_dist := coalesce(public.privacy_setting(in_user, 'hideDistance', 'false')::boolean, false);

  for r in
    select * from (
      select distinct on (p.id)
             p.id                        as uid,
             us.push_token               as tok,
             us.notifications            as prefs,
             mine.sport                  as sport,
             mine.rating                 as rating,
             st_distance(p.location, new_loc) / 1609.34 as miles
      from public.player_sports mine
      join public.player_sports theirs
        on theirs.sport = mine.sport and theirs.user_id <> in_user
      join public.profiles p on p.id = theirs.user_id
      left join public.user_settings us on us.user_id = p.id
      where mine.user_id = in_user
        and p.location is not null
        and st_dwithin(p.location, new_loc, 25000)
        and not coalesce(p.is_community, false)
        and coalesce(p.show_in_browse, true)
        and not public.is_blocked_between(p.id, in_user)
        and coalesce((us.notifications ->> 'newPlayers')::boolean, true)
        -- At most one "new player" alert per person per day.
        and not exists (
          select 1 from public.notifications n
          where n.user_id = p.id and n.type = 'new_player'
            and n.created_at > now() - interval '1 day')
      order by p.id, (mine.sport = 'tennis') desc
    ) candidates
    order by miles
    limit 100
  loop
    sport_word := case r.sport when 'pickleball' then 'pickleball' else 'tennis' end;
    level_txt  := case when r.rating is not null
                       then ', level ' || to_char(r.rating, 'FM90.0') else '' end;
    miles_txt  := case when hide_dist then ''
                       else ', about ' || greatest(1, round(r.miles))::int || ' mi away' end;

    -- In-app row reads "<Name> is a new tennis player near you, level 3.5. Say hi 👋"
    insert into public.notifications (user_id, actor_id, type, body, data)
    values (
      r.uid, in_user, 'new_player',
      'is a new ' || sport_word || ' player near you' || level_txt || '. Say hi 👋',
      jsonb_build_object('playerId', in_user, 'sport', r.sport)
    );
    sent := sent + 1;

    if r.tok is not null and r.tok <> ''
       and coalesce((r.prefs ->> 'push')::boolean, true) then
      perform public.send_expo_push(
        r.tok,
        'New ' || sport_word || ' player near you',
        new_name || level_txt || miles_txt || '. Say hi 👋',
        jsonb_build_object('type', 'new_player', 'playerId', in_user, 'sport', r.sport)
      );
    end if;
  end loop;

  update public.new_player_announcements set recipients = sent where user_id = in_user;
end;
$$;
revoke all on function public.announce_new_player(uuid) from public, anon, authenticated;

-- Fires when a profile becomes complete, or when its first sport is saved
-- (sign-up saves the profile first, then the sports). Never lets a problem
-- here stop someone from saving their profile.
create or replace function public.trg_announce_new_player()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_table_name = 'player_sports' then
    perform public.announce_new_player(new.user_id);
  else
    perform public.announce_new_player(new.id);
  end if;
  return null;
exception when others then
  raise warning 'announce_new_player skipped: %', sqlerrm;
  return null;
end;
$$;
revoke all on function public.trg_announce_new_player() from public, anon, authenticated;

drop trigger if exists trg_profiles_announce_insert on public.profiles;
create trigger trg_profiles_announce_insert
  after insert on public.profiles
  for each row
  when (new.name is not null and new.location is not null)
  execute function public.trg_announce_new_player();

drop trigger if exists trg_profiles_announce_update on public.profiles;
create trigger trg_profiles_announce_update
  after update on public.profiles
  for each row
  when ((old.name is null or old.location is null)
        and new.name is not null and new.location is not null)
  execute function public.trg_announce_new_player();

drop trigger if exists trg_player_sports_announce on public.player_sports;
create trigger trg_player_sports_announce
  after insert on public.player_sports
  for each row
  execute function public.trg_announce_new_player();


-- ------------------------------------------------------------
-- 2. Rescue unanswered play requests
-- Remind the other player after 1 day and again after 3 days, close the
-- request after 7 days (was 14), and when it closes tell the SENDER, with
-- three other players near them to try instead.
-- ------------------------------------------------------------

-- How many reminders a pending request has had (0, 1 or 2).
alter table public.match_requests
  add column if not exists reminder_count int not null default 0;
-- Requests already reminded under the old once-only rule count as one.
update public.match_requests
   set reminder_count = 1
 where reminded_at is not null and reminder_count = 0;

-- Same rules as before; a re-sent request now also restarts its reminders.
create or replace function public.guard_match_request_update()
returns trigger
language plpgsql
as $$
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;
  if new.from_user <> old.from_user or new.to_user <> old.to_user then
    raise exception 'A request can''t be moved to other people.' using errcode = 'P0001';
  end if;
  if new.status is distinct from old.status then
    if auth.uid() = old.to_user then
      if new.status not in ('accepted', 'declined') then
        raise exception 'You can only accept or decline this request.' using errcode = 'P0001';
      end if;
    elsif auth.uid() = old.from_user then
      if new.status <> 'pending' then
        raise exception 'Only the other player can answer your request.' using errcode = 'P0001';
      end if;
      if public.is_blocked_between(old.from_user, old.to_user) then
        raise exception 'You can''t send a request to this player.' using errcode = 'P0001';
      end if;
      -- A re-sent request is a fresh request for reminders and expiry.
      new.created_at := now();
      new.reminded_at := null;
      new.reminder_count := 0;
    end if;
  end if;
  return new;
end; $$;

-- Tell the sender a request went unanswered, with up to three other
-- players near them in the same sport: similar level, recently active,
-- not blocked, open to being found, and not already asked either way.
create or replace function public.notify_request_expired(in_sender uuid, in_ghost uuid, in_sport text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  sender_loc  geography;
  sport_key   text;
  ghost_name  text;
  ghost_first text;
  sport_word  text;
  pick_ids    uuid[];
  pick_names  text[];
  n           int;
  names_txt   text;
  body_text   text;
  push_body   text;
  tok         text;
  prefs       jsonb;
begin
  select p.location into sender_loc from public.profiles p where p.id = in_sender;
  sport_key := coalesce(
    in_sport,
    (select s.sport from public.player_sports s where s.user_id = in_sender order by s.sport desc limit 1)
  );
  select coalesce(nullif(trim(p.name), ''), 'They') into ghost_name
    from public.profiles p where p.id = in_ghost;
  ghost_name  := coalesce(ghost_name, 'They');
  ghost_first := left(split_part(ghost_name, ' ', 1), 24);
  sport_word  := case sport_key when 'pickleball' then 'pickleball' else 'tennis' end;

  if sender_loc is not null and sport_key is not null then
    select array_agg(t.id order by t.score), array_agg(t.first_name order by t.score)
      into pick_ids, pick_names
    from (
      select p.id,
             left(split_part(trim(p.name), ' ', 1), 24) as first_name,
             st_distance(p.location, sender_loc) / 1609.34
               + coalesce(abs(ps.rating - mine.rating) * 6, 6)
               - case when pp.last_seen_at > now() - interval '14 days' then 5 else 0 end
               + case when nullif(p.avatar, '') is null then 3 else 0 end as score
      from public.player_sports ps
      join public.profiles p on p.id = ps.user_id
      left join public.player_sports mine on mine.user_id = in_sender and mine.sport = sport_key
      left join public.user_settings us on us.user_id = p.id
      left join public.profile_private pp on pp.user_id = p.id
      where ps.sport = sport_key
        and p.id <> in_sender and p.id <> in_ghost
        and nullif(trim(p.name), '') is not null
        and p.location is not null
        and st_dwithin(p.location, sender_loc, 40234)  -- 25 miles
        and not coalesce(p.is_community, false)
        and coalesce(p.show_in_browse, true)
        and coalesce(us.privacy ->> 'profileVisibility', 'everyone') = 'everyone'
        and not public.is_blocked_between(in_sender, p.id)
        and not exists (
          select 1 from public.match_requests mr
          where (mr.from_user = in_sender and mr.to_user = p.id)
             or (mr.from_user = p.id and mr.to_user = in_sender))
      order by score
      limit 3
    ) t;
  end if;

  n := coalesce(array_length(pick_ids, 1), 0);
  names_txt := case n
    when 1 then pick_names[1]
    when 2 then pick_names[1] || ' and ' || pick_names[2]
    when 3 then pick_names[1] || ', ' || pick_names[2] || ' and ' || pick_names[3]
    else null end;

  -- In-app row reads "<Alex> didn't reply to your play request. …"
  if n > 0 then
    body_text := 'didn''t reply to your play request. Here '
      || case when n = 1 then 'is another ' || sport_word || ' player'
              else 'are ' || n || ' other ' || sport_word || ' players' end
      || ' near you: ' || names_txt || '.';
    push_body := 'Here ' || case when n = 1 then 'is another player' else 'are ' || n || ' other players' end
      || ' near you: ' || names_txt || '. Tap to say hi.';
  else
    body_text := 'didn''t reply to your play request. Post on the Court Board to find someone else to hit with.';
    push_body := 'Post on the Court Board to find someone else to hit with.';
  end if;

  insert into public.notifications (user_id, actor_id, type, body, data)
  values (
    in_sender, in_ghost, 'request_expired', body_text,
    jsonb_build_object(
      'sport', sport_key,
      'playerIds', to_jsonb(coalesce(pick_ids, '{}'::uuid[])),
      'ghostId', in_ghost,
      'ghostName', ghost_name)
  );

  select us.push_token, us.notifications into tok, prefs
    from public.user_settings us where us.user_id = in_sender;
  if tok is not null and tok <> ''
     and coalesce((prefs ->> 'push')::boolean, true)
     and coalesce((prefs ->> 'matchRequests')::boolean, true) then
    perform public.send_expo_push(
      tok,
      ghost_first || ' didn''t reply',
      push_body,
      jsonb_build_object(
        'type', 'request_expired',
        'sport', sport_key,
        'playerIds', to_jsonb(coalesce(pick_ids, '{}'::uuid[])),
        'ghostId', in_ghost,
        'ghostName', ghost_name)
    );
  end if;
end;
$$;
revoke all on function public.notify_request_expired(uuid, uuid, text) from public, anon, authenticated;

create or replace function public.run_daily_housekeeping()
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  r           record;
  tok         text;
  prefs       jsonb;
  sender_name text;
begin
  -- Remind the other player after 1 day, and once more after 3 days.
  for r in
    select id, from_user, to_user, reminder_count
    from public.match_requests
    where status = 'pending'
      and created_at > now() - interval '7 days'
      and (reminded_at is null or reminded_at < now() - interval '20 hours')
      and ((reminder_count = 0 and created_at < now() - interval '1 day')
        or (reminder_count = 1 and created_at < now() - interval '3 days'))
  loop
    update public.match_requests
       set reminder_count = r.reminder_count + 1, reminded_at = now()
     where id = r.id;
    select us.push_token, us.notifications into tok, prefs
      from public.user_settings us where us.user_id = r.to_user;
    if tok is not null and tok <> ''
       and coalesce((prefs ->> 'push')::boolean, true)
       and coalesce((prefs ->> 'matchRequests')::boolean, true) then
      select p.name into sender_name from public.profiles p where p.id = r.from_user;
      perform public.send_expo_push(
        tok,
        coalesce(nullif(sender_name, ''), 'Someone')
          || case when r.reminder_count = 0 then ' is waiting to hear back'
                  else ' is still waiting to hear back' end,
        case when r.reminder_count = 0 then 'Tap to reply to their play request.'
             else 'Their play request closes in a few days. Tap to reply.' end,
        jsonb_build_object('type', 'match_request', 'playerId', r.from_user)
      );
    end if;
  end loop;

  -- Requests nobody answered in a week close, and the sender hears about
  -- it with other players to try — unless the two have been chatting.
  for r in
    update public.match_requests
       set status = 'expired'
     where status = 'pending' and created_at < now() - interval '7 days'
    returning from_user, to_user, sport, created_at
  loop
    if not exists (
      select 1
      from public.messages m
      join public.conversation_participants cp
        on cp.conversation_id = m.conversation_id and cp.user_id = r.from_user
      where m.sender_id = r.to_user and m.created_at > r.created_at
    ) then
      begin
        perform public.notify_request_expired(r.from_user, r.to_user, r.sport);
      exception when others then
        raise warning 'notify_request_expired skipped: %', sqlerrm;
      end;
    end if;
  end loop;

  -- Old read notifications.
  delete from public.notifications where read and created_at < now() - interval '90 days';
end; $$;
revoke all on function public.run_daily_housekeeping() from public, anon, authenticated;


-- ------------------------------------------------------------
-- 3. "Last seen" — private
-- When someone last opened the app (updated at most every 15 minutes).
-- It lives in profile_private next to email and phone, NOT on profiles:
-- every signed-in user can read any column of profiles, while
-- profile_private is readable only by its owner. Only touch_last_seen()
-- writes it, and only for the signed-in user. Your stats dashboard reads
-- it with the service role ("came back" numbers).
-- ------------------------------------------------------------
alter table if exists public.profile_private
  add column if not exists last_seen_at timestamptz;

create or replace function public.touch_last_seen()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return; end if;
  insert into public.profile_private (user_id, last_seen_at)
  values (uid, now())
  on conflict (user_id) do update
    set last_seen_at = excluded.last_seen_at
    where profile_private.last_seen_at is null
       or profile_private.last_seen_at < now() - interval '15 minutes';
end;
$$;
revoke all on function public.touch_last_seen() from public, anon;
grant execute on function public.touch_last_seen() to authenticated;
-- <<< end of 2026-12-12 mirror

-- >>> mirror of supabase/migrations/2026-12-12_location_privacy.sql
-- (Kept identical to the migration. On a fresh database it is re-applied
-- by that migration after the earlier ones, so the final state is the same.)
-- ============================================================
-- 2026-12-12  Location privacy fix.
--
-- Bug: every Hit version saved the phone's GPS position to the profile each
-- time the app opened, so a player's map position (readable by anyone at
-- ~1 km precision) followed them around, and sometimes their city name too.
--
-- 1. From now on the app can't move a saved position unless the player
--    changes their city themselves (this protects every installed version,
--    including old ones, the moment it runs).
-- 2. Every existing player is moved back to the centre of the city they
--    have saved, so no GPS position stays stored for anyone.
--
-- Safe for all live app versions: editing your city still works exactly as
-- before (the app geocodes the new city and sends its centre).
-- Safe to re-run.
-- ============================================================

-- 1. Guard: a client may only change lat/lng together with the city.
create or replace function public.guard_profile_write()
returns trigger
language plpgsql
as $$
begin
  if current_user in ('anon', 'authenticated') then
    if tg_op = 'INSERT' then
      new.verified := false;
    else
      new.verified := old.verified;
      -- Same city → keep the saved position, whatever the app sends.
      if new.city is not distinct from old.city
         and old.lat is not null and old.lng is not null then
        new.lat := old.lat;
        new.lng := old.lng;
        new.location := old.location;
      end if;
    end if;
  end if;
  return new;
end; $$;

drop trigger if exists trg_guard_profile_write on public.profiles;
create trigger trg_guard_profile_write before insert or update
  on public.profiles for each row execute function public.guard_profile_write();

-- 2. Repair: move every player to the centre of their saved city.
-- (Centres looked up from OpenStreetMap, rounded to 2 decimals like the app.)
with centres(city, lat, lng) as (values
  ('91770', 34.06, -118.08),
  ('Agoura Hills, CA', 34.15, -118.77),
  ('Alameda, CA', 37.77, -122.24),
  ('Alexandria, VA', 38.81, -77.05),
  ('Anaheim, CA', 33.83, -117.91),
  ('Ashburn, VA', 39.03, -77.47),
  ('Barcelona, Barcelona', 41.38, 2.18),
  ('Berkeley, CA', 37.87, -122.27),
  ('Boston, MA', 42.36, -71.06),
  ('Brentwood, CA', 37.93, -121.7),
  ('Castro Valley, CA', 37.71, -122.07),
  ('Centennial, CO', 39.58, -104.88),
  ('Chula Vista, CA', 32.64, -117.08),
  ('Daly City, CA', 37.69, -122.47),
  ('Decatur, GA', 33.77, -84.3),
  ('Dublin, CA', 37.7, -121.94),
  ('El Segundo, CA', 33.92, -118.42),
  ('Emeryville, CA', 37.83, -122.29),
  ('Folsom, CA', 38.68, -121.18),
  ('Fountain Valley, CA', 33.7, -117.96),
  ('Hercules, CA', 38.02, -122.29),
  ('Huntington Beach, CA', 33.68, -118),
  ('irvine', 33.69, -117.83),
  ('Irvine, CA', 33.69, -117.83),
  ('Istanbul, Turkey', 41.01, 28.98),
  ('Lake Elsinore, CA', 33.67, -117.33),
  ('Lathrop, CA', 37.82, -121.28),
  ('los angeles', 34.05, -118.24),
  ('Los Angeles, CA', 34.05, -118.24),
  ('Madera, CA', 36.96, -120.06),
  ('Menlo Park, CA', 37.45, -122.18),
  ('Mililani, HI', 21.45, -158.01),
  ('Milpitas, CA', 37.43, -121.9),
  ('Mountain View, CA', 37.39, -122.08),
  ('Newport Beach, CA', 33.61, -117.87),
  ('Oakland, CA', 37.8, -122.27),
  ('Pasadena, CA', 34.15, -118.14),
  ('Pittsburg, CA', 38.03, -121.89),
  ('Pleasant Hill, CA', 37.95, -122.06),
  ('Pleasanton, CA', 37.66, -121.87),
  ('Rancho Cucamonga, CA', 34.12, -117.57),
  ('Redwood City, CA', 37.49, -122.23),
  ('Richmond, CA', 37.94, -122.35),
  ('Roseville, CA', 38.75, -121.29),
  ('Sacramento, CA', 38.58, -121.49),
  ('San Antonio, Central Luzon', 15.31, 120.85),
  ('San Diego, CA', 32.72, -117.16),
  ('San Francisco, CA', 37.79, -122.41),
  ('San Jacinto, CA', 33.78, -116.96),
  ('San Jose', 37.34, -121.89),
  ('San Jose, CA', 37.34, -121.89),
  ('San Marcos, CA', 33.14, -117.17),
  ('San Rafael, CA', 37.97, -122.53),
  ('San Ramon, CA', 37.76, -121.95),
  ('Santa Ana, CA', 33.75, -117.87),
  ('Santee, CA', 32.84, -116.97),
  ('Union City, CA', 37.59, -122.02),
  ('Vacaville, CA', 38.36, -121.99),
  ('Walnut Creek', 37.9, -122.06),
  ('Walnut Creek, CA', 37.9, -122.06),
  ('聖安娜, CA', 33.75, -117.87)
)
update public.profiles p
   set lat = c.lat, lng = c.lng   -- trg_profiles_location rebuilds `location`
  from centres c
 where p.city = c.city
   and (p.lat is distinct from c.lat or p.lng is distinct from c.lng);
-- <<< end of 2026-12-12 location mirror

-- >>> mirror of supabase/migrations/2026-12-26_privacy_and_reports.sql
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
-- <<< end of 2026-12-26 mirror

-- ============================================================
-- Done. Provisioned: profiles, player_sports, user_settings, blocks,
-- reports, match_requests, friendships, conversations, messages,
-- court_posts (+likes), communities (+members, posts, likes),
-- scheduled_hits, notifications — with RLS, triggers, PostGIS browse,
-- realtime and the media storage bucket.
-- ============================================================
