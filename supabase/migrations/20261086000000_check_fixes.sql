-- Comprehensive check of 1.3.7 (D-185): what was found on the server.
-- Works with every app version people have.
--   1. Tapping a friend on an automatic trip: my tap replaces the app's own
--      question instead of being refused as "asked enough".
--   2. The widget and the quick tile follow "available to…".
--   3. Two phones acting in the same instant never fail on each other.
--   4. The 🔥 number doesn't shrink when old talks are cleaned up.
--   5. The owner's code: deleting the account doesn't reset its count of
--      tries. (No limit for all accounts together, on purpose: strangers
--      could then lock the owner out.)
--   6. An invitation link between two people where one still had to approve
--      is that approval.

-- In order: the part before this one first.
do $$
begin
  if public.schema_version() < 85 then
    raise exception 'The part before this one is missing (server version %)', public.schema_version();
  end if;
end;
$$;

-- ------------------------------------------------- 1. my tap is the question

create or replace function public.asked_enough(p_user uuid, p_since timestamp with time zone)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with since as (
    select greatest(p_since, coalesce((
      select max(greatest(o.created_at, o.updated_at)) from match_offers o
      where p_user in (o.user_a, o.user_b)
        and not o.quick
        and (case when p_user = o.user_a then o.a_response else o.b_response end) = 'accept'
        and o.created_at >= p_since), p_since)) as t
  ), unanswered as (
    select count(*) as n from match_offers o, since
    where p_user in (o.user_a, o.user_b)
      and not o.quick
      and o.created_at >= since.t
      and o.status in ('declined', 'expired', 'cancelled')
      -- The app's own question that gave way to someone's tap was never
      -- theirs to answer: it doesn't count.
      and not (o.status = 'cancelled' and not o.direct and o.asked_by is not null)
      and (case when p_user = o.user_a then o.a_response else o.b_response end)
          is distinct from 'accept'
  )
  select case
    when exists (select 1 from availability where user_id = p_user and source = 'auto')
      then (select n >= 1 from unanswered)
    else (select n >= 3 from unanswered)
  end;
$function$;
create or replace function public.ask_friend(p_user uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := auth.uid();
  mine availability;
  theirs availability;
  lo uuid;
  hi uuid;
  why text;
  new_id uuid;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  perform pg_advisory_xact_lock(727274);
  -- Only the friends I tapped count (not friends tapping me).
  if (select count(*) from match_offers o
      where o.direct and o.asked_by = me
        and o.created_at > now() - interval '1 hour') >= 10 then
    return 'rate_limited';
  end if;
  -- I'm clearly here: a question I missed earlier no longer hides me.
  update availability set missed_at = null
  where user_id = me and missed_at is not null;
  -- The app's own question between us (made a moment ago, nobody
  -- answered yet) gives way to my tap: my direct ask replaces it, so the
  -- one who tapped is the one who calls (D-145, D-147).
  -- (asked_by on it says so: such a question counts against nobody.) If
  -- they can't be asked, the app's question stays as it was.
  begin
    update match_offers set status = 'cancelled', asked_by = me, updated_at = now()
    where status = 'pending' and not quick and not direct
      and user_a = least(me, p_user) and user_b = greatest(me, p_user)
      and ((a_response is null and b_response is null)
           -- only ⚡ answered it for them (owner, 2026-11-04)
           or (auto_accepted = p_user
               and (case when me = user_a then a_response else b_response end) is null));
    why := ask_check(me, p_user, true);
    if why <> 'ok' then raise exception using errcode = 'DB001'; end if;
  exception when sqlstate 'DB001' then null;
  end;
  if why <> 'ok' then return why; end if;
  select * into mine from availability where user_id = me;
  select * into theirs from availability where user_id = p_user;
  lo := least(me, p_user);
  hi := greatest(me, p_user);
  -- My own open question (if any) gives way to this one.
  update match_offers set status = 'cancelled', updated_at = now(),
         asked_by = case when direct then asked_by else me end
  where status = 'pending' and me in (user_a, user_b);
  insert into match_offers (user_a, user_b, expires_at, shared_until, last_talk, direct,
                            a_response, b_response, asked_by)
  values (lo, hi, least(mine.expires_at, theirs.expires_at, now() + interval '2 minutes'),
          case
            when mine.source = 'manual' and theirs.source = 'manual'
              then least(mine.expires_at, theirs.expires_at)
            when mine.source = 'manual' then mine.expires_at
            when theirs.source = 'manual' then theirs.expires_at
          end,
          (select max(o.accepted_at) from match_offers o
           where o.status = 'accepted' and o.talked and o.user_a = lo and o.user_b = hi),
          true,
          case when me = lo then 'accept' end,
          case when me = hi then 'accept' end,
          me)
  returning id into new_id;
  -- They said yes ahead of time for me while driving: connected now, and
  -- I call (D-153).
  if auto_yes_for(p_user, me) then
    perform answer_offer_as(p_user, new_id, true);
  end if;
  return 'asked';
end;
$function$;

-- ------------------------------------------------- 2. widget, tile, routine

-- One more way to call it (p_everyone); older apps call it as before.
drop function if exists public.device_start(text, text, integer, uuid);
create or replace function public.device_start(p_token text, p_mode text DEFAULT 'free'::text, p_minutes integer DEFAULT 30, p_circle uuid default null, p_everyone boolean default false)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := device_user(p_token);
  mins integer := least(greatest(coalesce(p_minutes, 30), 1), 180);
  until timestamptz;
  circle uuid := null;
begin
  if me is null then return null; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  if p_mode not in ('driving', 'walking', 'breakTime', 'free') then
    p_mode := 'free';
  end if;
  if p_circle is not null then
    if not exists (select 1 from circles where id = p_circle and owner = me) then
      return null;
    end if;
    circle := p_circle;
  elsif not coalesce(p_everyone, false) then
    -- The widget and the quick tile name no group: what I chose in
    -- "available to…" counts there too (D-156). A routine marked
    -- "everyone" says so (p_everyone, from 1.3.8).
    perform rebuild_audience(me);
    circle := (select audience_circle from profiles where id = me);
  end if;
  until := now() + make_interval(mins => mins);
  insert into availability (user_id, mode, started_at, expires_at, source, circle_id)
  values (me, p_mode, now(), until, 'manual', circle)
  on conflict (user_id) do update
    set mode = excluded.mode, started_at = now(), expires_at = until,
        source = 'manual', circle_id = circle, missed_at = null, quiet_until = null;
  update profiles set last_seen_at = now() where id = me;
  perform create_offers_for(me);
  return until;
end;
$function$;
revoke all on function public.device_start(text, text, integer, uuid, boolean) from public;
grant execute on function public.device_start(text, text, integer, uuid, boolean) to anon, authenticated;

-- ------------------------------------------- 3. the same order of locks

create or replace function public.clear_availability()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not_authenticated'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  delete from availability where user_id = me;
  update match_offers set status = 'cancelled', updated_at = now()
  where status = 'pending' and me in (user_a, user_b);
end;
$function$;
create or replace function public.device_stop(p_token text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := device_user(p_token);
begin
  if me is null then return 'bad_token'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  delete from availability where user_id = me;
  update match_offers set status = 'cancelled', updated_at = now()
  where status = 'pending' and me in (user_a, user_b);
  return 'stopped';
end;
$function$;
create or replace function public.auto_stop(p_token text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := device_user(p_token);
begin
  if me is null then return 'bad_token'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  if not exists (select 1 from availability where user_id = me and source = 'auto') then
    return 'nothing';
  end if;
  delete from availability where user_id = me and source = 'auto';
  update match_offers set status = 'cancelled', updated_at = now()
  where status = 'pending' and me in (user_a, user_b);
  return 'stopped';
end;
$function$;
create or replace function public.auto_start(p_token text, p_minutes integer DEFAULT 120)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := device_user(p_token);
  mins integer := least(greatest(coalesce(p_minutes, 120), 5), 180);
  cur availability;
  same_trip boolean;
  quiet integer;
  recent boolean;
begin
  if me is null then return 'bad_token'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  select coalesce(trip_quiet_minutes, 5),
         coalesce(last_auto_at > now() - interval '10 minutes', false)
  into quiet, recent from profiles where id = me;
  quiet := coalesce(quiet, 5);
  recent := coalesce(recent, false);
  select * into cur from availability where user_id = me and expires_at > now();
  if found and cur.source = 'manual' then
    return 'already_available';
  end if;
  same_trip := found and cur.source = 'auto'
    and cur.started_at > now() - interval '2 hours 50 minutes';
  if not same_trip and in_quiet_hours(me) then
    return 'quiet_hours';
  end if;
  -- The groups as they are now, not as they were when I chose (D-164).
  perform rebuild_audience(me);
  insert into availability (user_id, mode, started_at, expires_at, source, quiet_until, circle_id)
  values (me, 'driving', now(), now() + make_interval(mins => mins), 'auto',
          case when recent then now() else now() + make_interval(mins => quiet) end, (select audience_circle from profiles where id = me))
  on conflict (user_id) do update
    set mode = 'driving',
        started_at = case when same_trip then availability.started_at else now() end,
        expires_at = least(
          now() + make_interval(mins => mins),
          case when same_trip then availability.started_at else now() end + interval '3 hours'),
        source = 'auto',
        -- A trip is for the groups I last chose ("available to…", D-156),
        -- never the group of an earlier free window.
        circle_id = (select audience_circle from profiles where id = me),
        missed_at = case when same_trip then availability.missed_at end,
        quiet_until = case when same_trip then availability.quiet_until
                           else case when recent then now() else now() + make_interval(mins => quiet) end end;
  update profiles set last_seen_at = now(), last_auto_at = now() where id = me;
  perform create_offers_for(me);
  return 'available';
end;
$function$;
create or replace function public.set_availability(p_mode text, p_minutes integer, p_circle uuid DEFAULT NULL::uuid)
 RETURNS availability
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := auth.uid();
  result availability;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  if p_minutes is null or p_minutes < 1 or p_minutes > 180 then
    raise exception 'invalid_minutes';
  end if;
  if p_circle is not null and not exists (
    select 1 from circles where id = p_circle and owner = me) then
    raise exception 'invalid_circle';
  end if;
  insert into availability (user_id, mode, started_at, expires_at, source, circle_id)
  values (me, p_mode, now(), now() + make_interval(mins => p_minutes), 'manual', p_circle)
  on conflict (user_id) do update
    set mode = excluded.mode,
        started_at = excluded.started_at,
        expires_at = excluded.expires_at,
        source = 'manual',
        circle_id = excluded.circle_id,
        missed_at = null,
        quiet_until = null
  returning * into result;
  update profiles set last_seen_at = now() where id = me;
  perform create_offers_for(me);
  return result;
end;
$function$;
create or replace function public.device_phone_call(p_token text, p_on boolean)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := device_user(p_token);
  since timestamptz;
begin
  if me is null then return 'bad_token'; end if;
  -- The same order as answers (first the shared lock, then the rows): no deadlock.
  perform pg_advisory_xact_lock(727274);
  select case when phone_until is not null then coalesce(phone_since, now()) end
  into since from availability where user_id = me;
  update availability
  set phone_until = case when p_on then now() + interval '3 minutes' else null end,
      phone_since = case
        when not p_on then null
        when phone_until > now() then coalesce(phone_since, now())
        else now() end
  where user_id = me;
  if p_on then
    update match_offers set status = 'cancelled', updated_at = now()
    where status = 'pending' and me in (user_a, user_b);
  elsif since is not null then
    -- The phone call is over: so is my side of an app call agreed before it.
    update match_offers
    set ended_a = ended_a or me = user_a,
        ended_b = ended_b or me = user_b,
        updated_at = now()
    where status = 'accepted' and me in (user_a, user_b)
      and accepted_at is not null and accepted_at > now() - interval '2 hours'
      and accepted_at <= since
      and not (case when me = user_a then ended_a else ended_b end)
      and (not quick or (not_before is not null and not_before < now()));
  end if;
  return 'ok';
end;
$function$;

-- ----------------------------------------------------- 4. the 🔥 number

create table if not exists public.talk_counts (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  n integer not null default 0
);
alter table public.talk_counts enable row level security;
revoke all on public.talk_counts from anon, authenticated;
grant select on public.talk_counts to authenticated;
drop policy if exists talk_counts_own on public.talk_counts;
create policy talk_counts_own on public.talk_counts
  for select to authenticated using (user_id = (select auth.uid()));

create or replace function public.nightly_cleanup()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  delete from app_events where created_at < now() - interval '90 days';
  delete from crash_reports where created_at < now() - interval '90 days';
  -- Old offers, except each pair's last talk ("last talked …"). Of the
  -- talks that go, only how many there were stays (the 🔥 number).
  with gone as (
    delete from match_offers o
    where o.created_at < now() - interval '90 days'
      and o.status <> 'pending'
      and not (coalesce(o.talked, false) and o.accepted_at = (
        select max(x.accepted_at) from match_offers x
        where x.user_a = o.user_a and x.user_b = o.user_b and x.talked))
    returning o.user_a, o.user_b, o.status, o.talked
  )
  insert into talk_counts as t (user_id, n)
  select u.id, count(*) from gone g
  cross join lateral (values (g.user_a), (g.user_b)) u(id)
  where g.status = 'accepted' and g.talked
    and exists (select 1 from profiles p where p.id = u.id)
  group by u.id
  on conflict (user_id) do update set n = t.n + excluded.n;
  delete from contact_searches where at < now() - interval '2 days';
  delete from contact_search_counts where at < now() - interval '2 days';
  delete from owner_claims where at < now() - interval '1 day';
  delete from pair_snoozes where until < now() - interval '1 day';
  delete from talk_intents where expires_at < now() - interval '1 day';
  delete from invitations where expires_at < now() - interval '30 days';
  -- Notifications (D-119…D-121).
  delete from push_outbox where created_at < now() - interval '2 days';
  delete from trip_pushes where sent_at < now() - interval '2 days';
  delete from push_tokens where updated_at < now() - interval '180 days';
  delete from push_state
  where key like 'version_told:%' and updated_at < now() - interval '30 days';
  -- Supabase's own logs (2026-11-09): each on its own, so one that is
  -- missing or not allowed never stops the rest.
  begin
    execute 'delete from cron.job_run_details '
            'where start_time < now() - interval ''2 days''';
  exception when others then null;
  end;
  begin
    execute 'delete from net._http_response '
            'where created < now() - interval ''2 days''';
  exception when others then null;
  end;
end;
$function$;

create or replace function public.app_snapshot()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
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
    'old_talks', (select coalesce(sum(n), 0) from talk_counts where user_id = me),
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
$function$;

-- ------------------------------------------------------ 5. the owner's code

create or replace function public.claim_owner(p_code text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not_authenticated'; end if;
  -- (A deleted account's sign-in still works for a while.)
  if not exists (select 1 from profiles where id = me) then
    raise exception 'no_profile';
  end if;
  -- One attempt at a time per account, so the count can't be raced.
  perform pg_advisory_xact_lock(hashtext('claim_owner'), hashtext(me::text));
  if (select count(*) from owner_claims where user_id = me and at > now() - interval '1 hour') >= 5 then
    raise exception 'rate_limited';
  end if;
  insert into owner_claims (user_id) values (me);
  if not exists (
    select 1 from owner_secret
    where id = 1
      and code_hash = encode(extensions.digest('drivetalk-admin:' || btrim(coalesce(p_code, '')), 'sha256'), 'hex')
  ) then
    return false;
  end if;
  insert into app_owners (user_id) values (me) on conflict do nothing;
  return true;
end;
$function$;

create or replace function public.delete_my_account()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not_authenticated'; end if;
  -- (owner_claims stays for up to a day: deleting the account must not
  -- reset the count of tries.)
  delete from public.profiles where id = me;
  delete from auth.users where id = me;
end;
$function$;

-- --------------------------------------------- 6. a link is an approval

create or replace function public.get_invitation(p_token text)
 RETURNS TABLE(status text, inviter_name text, inviter_gender text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := auth.uid();
  inv invitations;
  p profiles;
begin
  select * into inv from invitations where token = p_token;
  if not found then
    return query select 'not_found'::text, null::text, null::text; return;
  end if;
  select * into p from profiles where id = inv.inviter_id;
  if me is not null and inv.inviter_id = me then
    return query select 'own'::text, p.display_name, p.gender; return;
  end if;
  -- One of us still has to approve the other (added from contacts): the
  -- link is that approval, so it isn't "already connected".
  if me is not null and are_connected(me, inv.inviter_id)
     and not awaits_approval(me, inv.inviter_id)
     and not awaits_approval(inv.inviter_id, me) then
    return query select 'already_connected'::text, p.display_name, p.gender; return;
  end if;
  if inv.accepted_by is not null then
    return query select 'used'::text, null::text, null::text; return;
  end if;
  if inv.expires_at <= now() then
    return query select 'expired'::text, null::text, null::text; return;
  end if;
  return query select 'valid'::text, p.display_name, p.gender;
end;
$function$;

create or replace function public.accept_invitation(p_token text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  me uuid := auth.uid();
  inv invitations;
begin
  if me is null then raise exception 'not_authenticated'; end if;
  if not exists (select 1 from profiles where id = me) then
    raise exception 'no_profile';
  end if;
  select * into inv from invitations where token = p_token for update;
  if not found then return 'not_found'; end if;
  if inv.inviter_id = me then return 'own'; end if;
  if are_connected(me, inv.inviter_id) then
    -- One of us still had to approve the other (added from contacts): a
    -- link one of us sent and the other opened is a yes from both.
    if inv.accepted_by is null and inv.expires_at > now()
       and (awaits_approval(me, inv.inviter_id) or awaits_approval(inv.inviter_id, me)) then
      update connections set pending_for = null
      where user_a = least(me, inv.inviter_id) and user_b = greatest(me, inv.inviter_id);
      update invitations set accepted_by = me, accepted_at = now() where id = inv.id;
      perform create_offers_for(me);
      return 'accepted';
    end if;
    return 'already_connected';
  end if;
  if inv.accepted_by is not null then return 'used'; end if;
  if inv.expires_at <= now() then return 'expired'; end if;
  if is_blocked_between(me, inv.inviter_id) then return 'not_found'; end if;
  -- They removed me after this link was made: the old link doesn't bring
  -- me back (a new invitation from them does).
  if exists (
    select 1 from removed_pairs r
    where r.user_a = least(me, inv.inviter_id) and r.user_b = greatest(me, inv.inviter_id)
      and r.removed_by = inv.inviter_id and r.created_at > inv.created_at) then
    return 'expired';
  end if;

  insert into connections (user_a, user_b, via_invitation)
  values (least(me, inv.inviter_id), greatest(me, inv.inviter_id), inv.id)
  on conflict do nothing;
  update invitations set accepted_by = me, accepted_at = now() where id = inv.id;
  -- If both happen to be available right now, offer a call.
  perform create_offers_for(me);
  return 'accepted';
end;
$function$;

-- Last: the version says 86 only once everything above is in.
create or replace function public.schema_version()
returns integer language sql immutable as $$ select 86 $$;
grant execute on function public.schema_version() to anon, authenticated;

insert into public.drivetalk_migrations (name)
values ('20261086000000_check_fixes') on conflict do nothing;

notify pgrst, 'reload schema';
