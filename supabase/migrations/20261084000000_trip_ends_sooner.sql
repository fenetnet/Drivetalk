-- DriveBond — trips end sooner and more precisely (owner, 2026-11-30).
--
-- App 1.3.5 ends a trip after 6 minutes standing still (was 10), on one
-- sure reading of walking, and also when walking away from a car whose
-- Bluetooth is still connected. Two server changes go with it:
-- 1. A trip may be registered for as little as 5 minutes (the app renews
--    every 2 minutes for 6): if a phone stops without saying so, friends
--    stop seeing "on the way" within 6 minutes instead of 15. Older apps
--    still ask for 15 and get 15.
-- 2. A trip that starts again within 10 minutes of the last one (a long
--    stop in traffic, a quick errand, a short gap with no reception) is
--    the same drive: no quiet minutes again.

alter table public.profiles add column if not exists last_auto_at timestamptz;

create or replace function public.auto_start(p_token text, p_minutes integer default 120)
returns text language plpgsql security definer set search_path = public as $$
declare
  me uuid := device_user(p_token);
  mins integer := least(greatest(coalesce(p_minutes, 120), 5), 180);
  cur availability;
  same_trip boolean;
  quiet integer;
  recent boolean;
begin
  if me is null then return 'bad_token'; end if;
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
$$;

-- Last: the version says 84 only once everything above is in.
create or replace function public.schema_version()
returns integer language sql immutable as $$ select 84 $$;
grant execute on function public.schema_version() to anon, authenticated;

insert into public.drivetalk_migrations (name)
values ('20261084000000_trip_ends_sooner') on conflict do nothing;
