-- ============================================================
-- One chat per person.
-- Run once in the Supabase SQL editor. Safe to re-run.
--
-- WHY THIS EXISTS
--   get_or_create_conversation matched on sport, so messaging the same
--   person about tennis and then pickleball started a second thread.
--
-- WHAT IT DOES
--   1. Merges any duplicate threads between the same two people into the
--      oldest one (messages are moved, nothing is deleted).
--   2. get_or_create_conversation now reuses the existing thread whatever
--      the sport. Privacy and blocking rules are unchanged.
-- ============================================================

-- ---- 1. Merge existing duplicates --------------------------
create temporary table _conv_merge on commit drop as
with pairs as (
  select c.id, c.created_at,
         a.user_id as u1, b.user_id as u2
  from public.conversations c
  join public.conversation_participants a on a.conversation_id = c.id
  join public.conversation_participants b on b.conversation_id = c.id and b.user_id > a.user_id
)
select id, first_value(id) over (partition by u1, u2 order by created_at, id) as keep
from pairs;

update public.messages m
  set conversation_id = g.keep
from _conv_merge g
where m.conversation_id = g.id and g.id <> g.keep;

delete from public.conversations c
using _conv_merge g
where c.id = g.id and g.id <> g.keep;

-- ---- 2. Reuse the thread regardless of sport ---------------
create or replace function public.get_or_create_conversation(other uuid, in_sport text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  conv uuid;
  me uuid := auth.uid();
  wcm text;
begin
  if me is null or other is null or other = me then
    raise exception 'Invalid conversation' using errcode = 'P0001';
  end if;
  if public.is_blocked_between(me, other) then
    raise exception 'You can''t message this player.' using errcode = 'P0001';
  end if;

  select c.id into conv
  from public.conversations c
  join public.conversation_participants cp1 on cp1.conversation_id = c.id and cp1.user_id = me
  join public.conversation_participants cp2 on cp2.conversation_id = c.id and cp2.user_id = other
  order by c.created_at, c.id
  limit 1;

  if conv is null then
    wcm := public.privacy_setting(other, 'whoCanMessage', 'everyone');
    if wcm in ('nobody', 'matches')
       and not (wcm = 'matches' and public.are_friends(me, other))
       and not exists (select 1 from public.match_requests r where r.from_user = other and r.to_user = me)
       and not exists (select 1 from public.scheduled_hits h where h.proposer_id = other and h.invitee_id = me)
    then
      raise exception 'This player only takes messages from people they''ve connected with. Send a play request instead.'
        using errcode = 'P0001';
    end if;
    insert into public.conversations (sport) values (in_sport) returning id into conv;
    insert into public.conversation_participants (conversation_id, user_id)
      values (conv, me), (conv, other);
  end if;
  return conv;
end; $$;

revoke all on function public.get_or_create_conversation(uuid, text) from public, anon;
grant execute on function public.get_or_create_conversation(uuid, text) to authenticated;
