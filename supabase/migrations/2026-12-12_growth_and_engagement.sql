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

-- Everyone who signed up before today counts as already announced, so
-- only real newcomers trigger alerts (re-running this changes nothing).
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

  select split_part(trim(p.name), ' ', 1), p.location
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
