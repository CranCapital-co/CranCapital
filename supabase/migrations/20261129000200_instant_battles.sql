-- Battles the moment troops arrive.
--
-- Arrivals used to wait for the once-a-minute job, so an attack could sit at
-- 100% for up to a minute (more while the job worked through the economy
-- first), and the map could show the old border a little longer. Now the
-- game asks for any arrivals that are due as soon as one reaches 100%, and
-- they're fought there and then (the minute job still catches anything
-- nobody was watching). Captures show at once: anything that changes the
-- map drops the shared copies of the world and of the ships at sea.

create or replace function game.world_changed() returns trigger
language plpgsql set search_path = game, pg_temp as $$
begin
  delete from game.api_cache where key in ('world_state', 'world_ships');
  return null;
end $$;

-- Fight every arrival that's due now (anyone's: they're due either way).
-- Returns how many were resolved.
create or replace function public.resolve_arrivals() returns int
language plpgsql security definer set search_path = game, pg_temp as $$
declare
  p game.players := game.me();
  v_mid bigint;
  v_n int := 0;
begin
  perform game.rate_limit(p.id::text, 'resolve_arrivals', 8, 12);
  for v_mid in select id from game.movements where status = 'moving' and arrive_at <= now() order by arrive_at limit 25 loop
    begin
      perform game.arrive(v_mid);
      v_n := v_n + 1;
    exception when others then
      raise warning 'arrival % failed: %', v_mid, sqlerrm;
      update game.movements set status = 'done', result = jsonb_build_object('error', sqlerrm) where id = v_mid and status = 'moving';
    end;
  end loop;
  return v_n;
end $$;

revoke all on function public.resolve_arrivals() from public, anon;
grant execute on function public.resolve_arrivals() to authenticated, service_role;
