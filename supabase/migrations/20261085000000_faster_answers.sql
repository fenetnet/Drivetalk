-- DriveBond — faster and smaller answers (owner, 2026-12-24: "do every
-- optimization possible"). The same information for everyone, exactly.
--
-- Measured on data the size of the real server's:
-- 1. "Did anything change?" (server 80) almost always said yes: the lists
--    came in no fixed order, and a friend merely opening the app moved
--    their row — 0 of 20 refreshes were recognized as "same". Now every
--    list has a fixed order.
-- 2. friends_activity() was more than half of the first answer's time, and
--    quick_status() most of the rest: they asked three small questions per
--    friend. Now one question for all friends together (older apps gain too).
-- 3. app_refresh(): while I'm free, the app asked twice on every refresh
--    ("anyone to offer me?" and then the data). Now one request does both —
--    half the waiting on the phone, half the requests and log lines.
--
-- Older apps keep calling what they call today; nothing is removed.

-- ------------------------------------------- 2. all friends in one question

create or replace function public.friends_activity()
returns table (user_id uuid, days integer)
language sql stable security definer set search_path = public as $$
  with me as materialized (select auth.uid() as id),
  f as (
    select c.user_b as id, c.pending_for from connections c, me where c.user_a = me.id
    union all
    select c.user_a, c.pending_for from connections c, me where c.user_b = me.id
  )
  select p.id, floor(extract(epoch from now() - p.last_seen_at) / 86400)::integer
  from f
  join profiles p on p.id = f.id
  cross join me
  where p.id <> me.id
    -- Not before they approved me, and not when they hide their status.
    and f.pending_for is distinct from p.id
    and p.hide_status is not true
    and not exists (select 1 from blocks b
                    where (b.blocker = me.id and b.blocked = p.id)
                       or (b.blocker = p.id and b.blocked = me.id));
$$;

create or replace function public.quick_status()
returns table (user_id uuid, mine boolean, theirs boolean)
language sql stable security definer set search_path = public as $$
  with me as materialized (select auth.uid() as id),
  q as (
    select q.member as id, true as mine, false as theirs from quick_picks q, me where q.owner = me.id
    union all
    select q.owner, false, true from quick_picks q, me where q.member = me.id
  )
  select q.id, bool_or(q.mine), bool_or(q.theirs)
  from q cross join me
  where q.id <> me.id
    and exists (select 1 from connections c
                where c.user_a = least(me.id, q.id) and c.user_b = greatest(me.id, q.id))
    and not exists (select 1 from blocks b
                    where (b.blocker = me.id and b.blocked = q.id)
                       or (b.blocker = q.id and b.blocked = me.id))
  group by q.id;
$$;
create index if not exists quick_picks_member_idx on public.quick_picks (member);

-- ------------------------------------------------------- 1. a fixed order

-- (The same two functions as before, with a fixed order inside.)
create or replace function public.auto_yes_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not_authenticated'; end if;
  return jsonb_build_object(
    'on', (select auto_yes from profiles where id = me),
    'min', (select auto_yes_min from profiles where id = me),
    -- Free to talk this many minutes after a trip starts (server 81).
    'trip_quiet', (select trip_quiet_minutes from profiles where id = me),
    'instant', coalesce((
      select jsonb_agg(a.user_id order by a.user_id)
      from connections c
      join availability a
        on a.user_id = case when c.user_a = me then c.user_b else c.user_a end
      join profiles p on p.id = a.user_id and p.auto_yes
      where me in (c.user_a, c.user_b) and c.pending_for is null
        and not is_anonymous(me)
        and a.mode = 'driving' and a.expires_at > now()
        -- Only friends I may see as free right now (D-164).
        and not hides_status(a.user_id)
        and not is_anonymous(a.user_id)
        and sees_free_apart_from_name(me, a)
        -- The first minutes of a trip a tap gets "busy": no ring then.
        and (a.quiet_until is null or a.quiet_until <= now())
        and auto_yes_for(a.user_id, me)), '[]'::jsonb));
end;
$$;

create or replace function public.my_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $$
declare
  me uuid := auth.uid();
  p profiles;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  select * into p from profiles where id = me;
  return jsonb_build_object(
    'anonymous', p.anonymous,
    'hide_in_call', p.hide_in_call,
    'quiet_from', p.quiet_from,
    'quiet_to', p.quiet_to,
    'quiet_days', p.quiet_days,
    'quiet_ranges', quiet_list(p),
    'auto_missed', p.auto_missed,
    'trip_notify', p.trip_notify,
    -- free friends I can't see by name (theirs or my "without my name")
    'hidden_free', (
      select count(*) from availability a
      where a.user_id in (select friend_ids(me))
        and sees_free_apart_from_name(me, a)
        and (is_anonymous(a.user_id) or p.anonymous)
        and not coalesce(a.call_until > now() or a.phone_until > now(), false)),
    -- friends who added me from their contacts and wait for me to keep them
    'pending', coalesce((
      select jsonb_agg(case when c.user_a = me then c.user_b else c.user_a end
                       order by c.user_a, c.user_b)
      from connections c
      where c.pending_for = me), '[]'::jsonb));
end;
$$;

create or replace function public.app_snapshot()
returns jsonb language plpgsql stable set search_path = public as $$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not_authenticated'; end if;
  return jsonb_build_object(
    'profiles', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from (
      select id, display_name, gender, photo_version from profiles) x),
    'availability', (select coalesce(jsonb_agg(to_jsonb(x) order by x.user_id), '[]') from (
      select user_id, mode, expires_at, source, call_until, phone_until,
             missed_at, quiet_until
      from availability) x),
    'offers', (select coalesce(jsonb_agg(to_jsonb(x) order by x.updated_at desc, x.id), '[]') from (
      select * from match_offers
      where updated_at > now() - interval '12 hours'
      order by updated_at desc, id limit 50) x),
    'talks', (select coalesce(jsonb_agg(to_jsonb(x) order by x.updated_at desc, x.user_a, x.user_b), '[]') from (
      select user_a, user_b, updated_at from match_offers
      where status = 'accepted' and talked
      order by updated_at desc, user_a, user_b limit 300) x),
    'intents', (select coalesce(jsonb_agg(to_jsonb(x) order by x.to_user), '[]') from (
      select to_user, expires_at from talk_intents) x),
    'circles', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from (
      select c.id, c.name, c.quick, c.show_modes,
             (select coalesce(jsonb_agg(jsonb_build_object('member', m.member) order by m.member), '[]')
              from circle_members m where m.circle_id = c.id) as circle_members
      from circles c) x),
    'ratings', (select coalesce(jsonb_agg(to_jsonb(x) order by x.friend), '[]') from (
      select friend, rating from friend_ratings) x),
    'activity', (select coalesce(jsonb_agg(to_jsonb(x) order by x.user_id), '[]') from friends_activity() x),
    'hide', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
      select hide_status from profiles where id = me) x),
    'others', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from (
      select show_modes from others_visibility) x),
    'askable', (select coalesce(jsonb_agg(x order by x), '[]') from askable_friends() x),
    'status', my_status(),
    'quick', (select coalesce(jsonb_agg(to_jsonb(x) order by x.user_id), '[]') from quick_status() x),
    'pauses', (select coalesce(jsonb_agg(to_jsonb(x) order by x.user_id), '[]') from my_pauses() x),
    'mine', (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from my_availability_details() x),
    'auto_yes', auto_yes_status(),
    'usual', (select coalesce(jsonb_agg(to_jsonb(x) order by x.user_id, x.days, x.start_minute), '[]')
              from friends_usual_times() x)
  );
end;
$$;

-- ------------------------------------------------------ 3. one request

-- p_nudge: I'm free — first see whether someone can be offered to me.
create or replace function public.app_refresh(p_hash text default null, p_nudge boolean default false)
returns json language plpgsql volatile set search_path = public as $$
declare
  t text;
  h text;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if p_nudge then
    begin
      perform nudge_offers();
    exception when others then null; -- never without the data because of it
    end;
  end if;
  t := app_snapshot()::text;
  h := md5(t);
  if p_hash is not null and p_hash = h then
    return json_build_object('same', true, 'hash', h);
  end if;
  -- Already text: sent as it is, not taken apart and built again.
  return (left(t, -1) || ', "hash": "' || h || '"}')::json;
end;
$$;
revoke all on function public.app_refresh(text, boolean) from public, anon;
grant execute on function public.app_refresh(text, boolean) to authenticated;

-- Last: the version says 85 only once everything above is in.
create or replace function public.schema_version()
returns integer language sql immutable as $$ select 85 $$;
grant execute on function public.schema_version() to anon, authenticated;

insert into public.drivetalk_migrations (name)
values ('20261085000000_faster_answers') on conflict do nothing;

notify pgrst, 'reload schema';
