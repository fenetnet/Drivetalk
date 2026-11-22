-- DriveBond — don't close the API's own connections (owner, 2026-11-22).
--
-- Part 45 (server 77) closed connections idle for 15 minutes every hour,
-- including those of the API (PostgREST, role authenticator). The
-- measurement on 22/11 showed the side effect: each time, the API reloads
-- its whole picture of the database (~480 reloads of ~0.5–0.6 s, the
-- heaviest single queries on the server) and the next requests run on
-- "cold" connections. The API already closes its own idle connections by
-- itself, gently. So from now on only idle dashboard / job connections
-- (role postgres) are closed. Older apps: nothing changes.

create or replace function private.close_idle_connections()
returns integer language plpgsql security definer set search_path = public as $$
declare
  n integer := 0;
  p integer;
begin
  for p in
    select a.pid from pg_stat_activity a
    where a.backend_type = 'client backend'
      and a.pid <> pg_backend_pid()
      and a.datname = current_database()
      and a.usename = 'postgres'
      and a.state = 'idle'
      and a.state_change < now() - interval '15 minutes'
  loop
    begin
      if pg_terminate_backend(p) then n := n + 1; end if;
    exception when others then null;
    end;
  end loop;
  return n;
end;
$$;
revoke all on function private.close_idle_connections() from public, anon, authenticated;

-- Last: the version says 83 only once everything above is in.
create or replace function public.schema_version()
returns integer language sql immutable as $$ select 83 $$;
grant execute on function public.schema_version() to anon, authenticated;

insert into public.drivetalk_migrations (name)
values ('20261083000000_keep_api_connections') on conflict do nothing;
