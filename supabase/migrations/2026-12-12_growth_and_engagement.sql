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
