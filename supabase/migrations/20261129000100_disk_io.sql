-- Less disk work, so the database stays inside the small plan's disk budget.
--
-- The once-a-minute job rewrote hundreds of rows a minute whether anything
-- had changed or not. Every rewrite goes to the write-ahead log, and every
-- page it touches is copied and flushed again at each checkpoint. Now:
--
--   * Businesses of players who aren't online tick every 10 minutes instead
--     of every minute. Each tick covers the time since the last one, so
--     they earn exactly the same; online players still tick every minute.
--   * Countries led by a player who isn't online run their economy every
--     15 minutes, like AI countries (same totals, worked out from the time).
--   * Overseas import prices recover every 10 minutes (the same recovery),
--     and only the prices that are off normal are written.
--   * Loans charge every 10 minutes instead of every minute (same totals).
--   * A country's economy writes its row once, not three times; an AI turn
--     only writes the taxes and budget when they change, and schedules its
--     next turn in the same write.
--   * World scores and war scores only rewrite the rows that changed.
--   * The shared answer cache, the rate limiter and the tick log are
--     unlogged: they never touch the write-ahead log (they are rebuilt on
--     their own if the database ever restarts after a crash).


alter table game.api_cache set unlogged;
alter table game.rate_buckets set unlogged;
alter table game.tick_log set unlogged;

-- True at most once per p_every for a key (and the first time it's asked).
create or replace function game.every(p_key text, p_every interval) returns boolean
language plpgsql set search_path = game, pg_temp as $$
declare
  v_last timestamptz;
begin
  select ts into v_last from game.state where key = p_key for update;
  if not found then
    insert into game.state (key, ts) values (p_key, now()) on conflict (key) do nothing;
    return found;
  end if;
  if v_last > now() - p_every then return false; end if;
  update game.state set ts = now() where key = p_key;
  return true;
end $$;

create or replace procedure game.tick()
language plpgsql as $$
declare
  v_start timestamptz := clock_timestamp();
  v_ids bigint[];
  v_id bigint;
  v_uids uuid[];
  v_uid uuid;
  v_dt float8;
  v_good text;
  v_n int := 0;
  v_err int := 0;
begin
  -- Only one tick at a time (session lock: released when pg_cron's
  -- connection closes, even if something below fails).
  if not pg_try_advisory_lock(424242) then
    return;
  end if;
  -- Online players' businesses every minute; everyone else's every 10
  -- minutes (a tick covers the time since the last, so totals are the same).
  select coalesce(array_agg(b.id order by b.owner_id, b.id), '{}') into v_ids
    from game.businesses b join game.players p on p.id = b.owner_id
   where b.status in ('open', 'closed')
     and (b.last_tick_at < now() - interval '10 minutes'
          or (b.last_tick_at < now() - interval '15 seconds' and p.last_seen_at > now() - interval '15 minutes'));
  commit;
  foreach v_id in array v_ids loop
    if game.tick_business_safe(v_id) then v_n := v_n + 1; else v_err := v_err + 1; end if;
    commit;
  end loop;
  -- Property income and tax, one owner at a time.
  v_dt := game.property_due();
  v_uids := case when v_dt > 0 then game.property_owners() else '{}' end;
  commit;
  foreach v_uid in array v_uids loop
    perform game.property_one(v_uid, v_dt);
    commit;
  end loop;
  if not game.tick_stage_safe('shipments') then v_err := v_err + 1; end if;
  commit;
  for v_good in select id from game.goods order by id loop
    if not game.tick_stage_safe('market', v_good) then v_err := v_err + 1; end if;
    commit;
  end loop;
  if not game.tick_stage_safe('finance') then v_err := v_err + 1; end if;
  commit;
  -- Net worth every 10 minutes, one player at a time.
  if game.worth_due() then
    select coalesce(array_agg(id), '{}') into v_uids from game.players where status = 'active' and last_seen_at > now() - interval '3 days';
    commit;
    foreach v_uid in array v_uids loop
      perform game.worth_one(v_uid);
      commit;
    end loop;
    perform game.markets_stats();
  end if;
  commit;
  if not game.tick_stage_safe('hourly') then v_err := v_err + 1; end if;
  insert into game.tick_log (started_at, finished_at, businesses, errors) values (v_start, clock_timestamp(), v_n, v_err);
  commit;
  perform pg_advisory_unlock(424242);
end $$;
create or replace procedure game.world_run()
language plpgsql as $$
declare
  v_ids text[];
  v_id text;
  v_stage text;
begin
  if not pg_try_advisory_lock(434343) then return; end if;
  -- Countries whose leader is online every minute (their income keeps
  -- flowing); the rest every few minutes, a slice at a time (the economy
  -- is worked out from the time since it last ran, so totals are the same).
  select coalesce(array_agg(n.id order by n.id), '{}') into v_ids from game.nations n
   where n.status = 'active'
     and (n.last_econ_at < now() - make_interval(mins => coalesce(game.cfg('ai_econ_minutes'), 4)::int)
          or (n.leader_id is not null
              and exists (select 1 from game.players p where p.id = n.leader_id and p.last_seen_at > now() - interval '15 minutes')));
  commit;
  foreach v_id in array v_ids loop
    perform game.world_economy_one(v_id);
    commit;
  end loop;
  foreach v_stage in array array['training', 'construction', 'arrivals', 'wars', 'revolts', 'diplomacy'] loop
    begin
      perform game.world_stage(v_stage);
    exception when others then
      raise warning 'world stage % failed: %', v_stage, sqlerrm;
    end;
    commit;
  end loop;
  select coalesce(array_agg(id order by next_think_at), '{}') into v_ids from (
    select id, next_think_at from game.nations where leader_id is null and status = 'active' and next_think_at <= now()
     order by next_think_at limit coalesce(game.cfg('ai_think_per_minute'), 25)::int) x;
  commit;
  foreach v_id in array v_ids loop
    perform game.world_ai_one(v_id);
    commit;
  end loop;
  foreach v_stage in array array['scores', 'away'] loop
    begin
      perform game.world_stage(v_stage);
    exception when others then
      raise warning 'world stage % failed: %', v_stage, sqlerrm;
    end;
    commit;
  end loop;
  perform pg_advisory_unlock(434343);
end $$;
create or replace function game.deliver_shipments() returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  s game.shipments;
  g game.goods;
  k float8;
  v_mult float8;
  v_value bigint;
begin
  for s in select * from game.shipments where status = 'in_transit' and arrive_at <= now() order by arrive_at for update skip locked loop
    select * into g from game.goods where id = s.good_id;
    if s.kind = 'transfer' then
      if game.storage_used(s.owner_id, s.to_city) + s.qty > game.storage_capacity(s.owner_id, s.to_city) then
        continue; -- waits at the dock until there's room
      end if;
      perform game.stock_add(s.owner_id, s.to_city, s.good_id, s.qty, false);
      update game.shipments set status = 'delivered' where id = s.id;
      perform game.notify(s.owner_id, 'shipment', format('%s %s arrived in %s', s.qty, g.name, (select name from game.cities where id = s.to_city)), null,
        jsonb_build_object('shipment', s.id));
    else
      insert into game.import_markets (city_id, good_id) values (s.to_city, s.good_id) on conflict do nothing;
      v_mult := game.import_mult(s.to_city, s.good_id);
      k := ln(1.1) / (g.depth * 2);
      v_value := floor(g.base_price * v_mult * (1 - exp(-k * s.qty)) / k);
      update game.import_markets set ref_mult = ref_mult * exp(-k * s.qty) where city_id = s.to_city and good_id = s.good_id;
      perform game.money(s.owner_id, v_value, 'export', format('Export: %s %s sold in %s', s.qty, g.name, (select name from game.cities where id = s.to_city)),
        jsonb_build_object('shipment', s.id, 'good', s.good_id, 'qty', s.qty));
      update game.shipments set status = 'delivered', delivered_value = v_value where id = s.id;
      perform game.award(s.owner_id, 'first_export');
      perform game.notify(s.owner_id, 'shipment', format('Export sold: %s', game.fmt(v_value)),
        format('%s %s sold to buyers in %s.', s.qty, g.name, (select name from game.cities where id = s.to_city)),
        jsonb_build_object('shipment', s.id));
    end if;
  end loop;
  -- Overseas prices recover toward normal: 0.4% of the gap a minute,
  -- applied every 10 minutes, to the prices that are off normal.
  if game.every('import_drift', interval '10 minutes') then
    update game.import_markets
       set ref_mult = case when abs(1 - ref_mult) < 0.0005 then 1 else 1 - (1 - ref_mult) * power(0.996, 10) end
     where ref_mult <> 1;
  end if;
end $$;
create or replace function game.finance_tick() returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  l game.loans;
  v_days float8;
  v_interest bigint;
  v_instal bigint;
  v_due bigint;
begin
  for l in select * from game.loans where status = 'active' and last_charge_at < now() - interval '10 minutes' for update skip locked loop
    v_days := least(1, extract(epoch from now() - l.last_charge_at) / 86400.0);
    v_interest := round(l.outstanding * l.rate_daily / 100.0 * v_days);
    v_instal := least(l.outstanding, ceil(l.principal::numeric / l.term_days * v_days)::bigint);
    v_due := v_interest + v_instal + l.missed;
    if v_interest > 0 then
      update game.loans set outstanding = outstanding + v_interest where id = l.id;
      l.outstanding := l.outstanding + v_interest;
    end if;
    if v_due > 0 and game.try_money(l.borrower_id, -least(v_due, l.outstanding),
        case when l.bank_id is null then 'npc_loan_repay' else 'loan_repay' end, 'Loan repayments', jsonb_build_object('loan', l.id), true) then
      perform game.pay_lender(l, least(v_due, l.outstanding), v_interest);
      update game.loans set outstanding = outstanding - least(v_due, l.outstanding), missed = 0, missed_since = null, last_charge_at = now(),
             status = case when outstanding - least(v_due, l.outstanding) <= 0 then 'repaid' else 'active' end,
             closed_at = case when outstanding - least(v_due, l.outstanding) <= 0 then now() end
       where id = l.id;
    else
      update game.loans set missed = missed + v_instal + v_interest, missed_since = coalesce(missed_since, now()), last_charge_at = now() where id = l.id;
      if coalesce(l.missed_since, now()) < now() - make_interval(days => game.cfg('default_days')::int) then
        update game.loans set status = 'defaulted', closed_at = now() where id = l.id;
        update game.players set credit_blocked_until = now() + interval '30 days' where id = l.borrower_id;
        perform game.notify(l.borrower_id, 'bank', 'You defaulted on a loan', 'You can''t borrow again for 30 days.', jsonb_build_object('loan', l.id));
        if l.lender_id is not null then
          perform game.notify(l.lender_id, 'bank', 'A borrower defaulted', format('%s of the loan won''t be repaid.', game.fmt(l.outstanding)),
            jsonb_build_object('loan', l.id));
        end if;
      end if;
    end if;
  end loop;
  perform game.events_tick();
end $$;
create or replace function game.world_scores() returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  w record;
begin
  update game.nations n set share = x.share, power = x.power
    from (select c.id,
                 coalesce((select sum(value) from game.territories t where t.controller_id = c.id), 0) share,
                 round(game.military_power(c.id) + c.income_h / 20000.0
                       + 15 * (select count(*) from game.nation_techs where nation_id = c.id)
                       + 25 * (select count(*) from game.territories t where t.controller_id = c.id)) power
            from game.nations c where c.status = 'active') x
   where x.id = n.id and (n.share, n.power) is distinct from (x.share, x.power);
  update game.nations set share = 0, power = 0, world_rank = null
   where status = 'fallen' and (share <> 0 or power <> 0 or world_rank is not null);
  update game.nations n set world_rank = r.rk
    from (select id, row_number() over (order by share desc, power desc) rk from game.nations where status = 'active') r
   where r.id = n.id and n.world_rank is distinct from r.rk;
  for w in select leader_id, share from game.nations where leader_id is not null loop
    perform game.count_max(w.leader_id, 'domination', floor(w.share * 1000)::bigint);
  end loop;
  perform game.world_coalitions();
end $$;
create or replace function game.ai_think(p_id text) returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  n game.nations;
  s int;
  tr jsonb;
  v_aggr numeric;
  v_caution numeric;
  v_eco numeric;
  v_wars int;
  e jsonb;
  v_power numeric;
  v_threat numeric;
  v_floor numeric;
  v_desired numeric;
  v_tech text;
  v_target text;
  v_atk_need numeric;
  v_tax text;
  v_rp int;
  v_ip int;
begin
  select * into n from game.nations where id = p_id for update;
  if n.leader_id is not null or n.status <> 'active' then return; end if;
  if not exists (select 1 from game.territories where controller_id = p_id) then return; end if;
  s := n.ai_skill;
  tr := game.ai_traits(n.personality);
  v_aggr := (tr ->> 'aggr')::numeric;
  v_caution := (tr ->> 'caution')::numeric;
  v_eco := (tr ->> 'eco')::numeric;
  v_wars := game.active_wars(p_id);
  e := game.nation_income(p_id);
  v_power := game.military_power(p_id);
  select coalesce(sum(game.military_power(x) * game.ai_noise(p_id, x, s) * game.ai_hostility(p_id, x)), 0) into v_threat
    from game.ai_neighbours(p_id) x;

  -- 1. Taxes and budget.
  v_tax := case when n.stability < 45 then 'low'
                when v_wars > 0 and n.treasury < 3 * n.upkeep_h then 'high'
                when n.stability > 80 and v_aggr >= 0.7 then 'high'
                else 'normal' end;
  v_rp := case when (e ->> 'net')::numeric < 0 and n.treasury < 6 * n.upkeep_h then 5
               when v_wars > 0 then 10 else 10 + round(15 * v_eco)::int end;
  v_ip := case when (e ->> 'net')::numeric < 0 or v_wars > 0 then 0
               when s >= 3 and v_threat > v_power * 1.5 then 5 else 5 + round(15 * v_eco)::int end;
  if (n.tax, n.research_pct, n.infra_pct) is distinct from (v_tax, v_rp, v_ip) then
    update game.nations set tax = v_tax, research_pct = v_rp, infra_pct = v_ip where id = p_id;
  end if;

  -- 2. Research.
  if n.researching is null then
    v_tech := game.ai_pick_tech(p_id, s, n.personality, v_threat > v_power,
                                (select landlocked from game.territories where id = p_id));
    if v_tech is not null then perform game.do_research(p_id, v_tech); end if;
  end if;

  -- 3. The army it needs: enough for its threats (scaled by caution), more
  --    at war, and enough to win the war it is planning.
  -- A standing army worth a share of income in upkeep (bigger for hawks).
  v_floor := greatest(10 + 3 * sqrt((select coalesce(sum(gdp_bn), 0) from game.territories where controller_id = p_id)),
                      n.income_h * (0.12 + 0.15 * v_aggr) / 5333.0);
  v_desired := greatest(v_floor, v_threat * (0.7 + 0.6 * v_caution));
  if v_wars > 0 then v_desired := v_desired * 1.3; end if;
  if v_power < v_desired then
    perform game.ai_recruit(p_id, s, v_desired - v_power, v_aggr);
  end if;
  -- Preparing an offensive (a denounced target, or a war on): enough attack
  -- to break the enemy front by this government's margin.
  v_target := coalesce(n.ai ->> 'target',
    (select case when w.attacker_id = p_id then w.defender_id else w.attacker_id end from game.wars w
      where w.status = 'active' and p_id in (w.attacker_id, w.defender_id) order by w.started_at limit 1));
  if v_target is not null and v_aggr >= 0.4 then
    v_atk_need := game.ai_front_defence(p_id, v_target, s) * (1.3 + 0.8 * v_caution) / 0.75;
    if game.attack_strength(p_id) < v_atk_need then
      perform game.ai_recruit(p_id, s, v_atk_need - game.attack_strength(p_id), v_aggr, true);
    end if;
  end if;

  -- 4. One building project.
  perform game.ai_build(p_id, s, tr, v_threat, v_power, v_wars);

  -- 5. Deployment (skill 3+).
  if s >= 3 then
    begin
      perform game.ai_deploy(p_id, s, v_caution);
    exception when others then null;
    end;
  end if;

  -- 6. War: fight, make peace, or plan the next one.
  if v_wars > 0 then
    perform game.ai_attack(p_id, s, v_caution);
    perform game.ai_peace(p_id, v_aggr);
  end if;
  perform game.ai_war_plans(p_id, s, tr, game.attack_strength(p_id), v_wars);

  -- 7. Diplomacy.
  perform game.ai_diplomacy(p_id, s, tr, v_threat, v_power);

  update game.nations
     set next_think_at = now() + make_interval(secs => ((60 * (4 + 2 * (6 - s)) + floor(random() * 120))
                                                        * greatest(0.5, coalesce(game.cfg('ai_think_mult'), 1)))::int)
   where id = p_id;
end $$;
create or replace function game.world_ai_one(p_id text) returns void
language plpgsql set search_path = game, pg_temp as $$
begin
  begin
    perform game.ai_think(p_id);
  exception when others then
    raise warning 'ai % failed: %', p_id, sqlerrm;
  end;
  -- The turn schedules the next one; this only catches a turn that failed
  -- or ended early.
  update game.nations
     set next_think_at = now() + make_interval(secs => ((60 * (4 + 2 * (6 - ai_skill)) + floor(random() * 120))
                                                        * greatest(0.5, coalesce(game.cfg('ai_think_mult'), 1)))::int)
   where id = p_id and next_think_at <= now();
end $$;
create or replace function game.nation_economy(p_id text) returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  n game.nations;
  e jsonb;
  dt numeric;
  v_net numeric;
  v_pay numeric;
  v_upkeep numeric;
  v_tech game.techs;
  v_base numeric;
  v_left numeric;
  v_treasury bigint;
  v_bank numeric;
  v_done boolean := false;
begin
  select * into n from game.nations where id = p_id for update;
  dt := least(1.0, extract(epoch from now() - n.last_econ_at) / 3600.0);
  if dt <= 0 then return; end if;
  e := game.nation_income(p_id);
  v_treasury := n.treasury;
  if n.leader_id is not null then
    -- What the country pays its leader: taxes after the research and
    -- infrastructure budgets. Upkeep comes out of the leader's cash.
    v_pay := ((e ->> 'gross')::numeric - (e ->> 'research')::numeric - (e ->> 'infrastructure')::numeric) * dt;
    v_upkeep := ((e ->> 'upkeep_units')::numeric + (e ->> 'upkeep_buildings')::numeric) * dt;
    if round(v_pay) >= 1 then
      perform game.money(n.leader_id, round(v_pay)::bigint, 'nation_income', 'Taxes from ' || n.name, jsonb_build_object('nation', p_id), true);
    end if;
    if round(v_upkeep) >= 1 and not game.try_money(n.leader_id, -round(v_upkeep)::bigint, 'military_upkeep', 'Upkeep in ' || n.name, jsonb_build_object('nation', p_id), true) then
      -- Unpaid troops desert.
      update game.garrisons set qty = floor(qty * (1 - 0.03 * dt)) where nation_id = p_id;
    end if;
    -- Anything left in an old treasury goes to the leader.
    if n.treasury > 0 then
      perform game.money(n.leader_id, n.treasury, 'nation_income', 'Treasury of ' || n.name, jsonb_build_object('nation', p_id));
      v_treasury := 0;
    end if;
  else
    v_net := (e ->> 'net')::numeric * dt;
    if n.treasury + v_net < 0 then
      update game.garrisons set qty = floor(qty * (1 - 0.03 * dt)) where nation_id = p_id;
      v_treasury := 0;
    else
      v_treasury := n.treasury + round(v_net)::bigint;
    end if;
  end if;
  -- Infrastructure raises development (and so income) in the homeland and annexed land.
  select sum(income) into v_base from game.territories where owner_id = p_id and controller_id = p_id;
  if coalesce(v_base, 0) > 0 and (e ->> 'infrastructure')::numeric > 0 then
    update game.territories set development = least(2, development + (e ->> 'infrastructure')::numeric * dt / (v_base * 40))
     where owner_id = p_id and controller_id = p_id and development < 2;
  end if;
  update game.territories set damage = greatest(0, damage - 0.02 * dt) where owner_id = p_id and damage > 0;
  -- Research: the bank feeds the current project.
  v_bank := n.research_bank + (e ->> 'rp')::numeric * dt;
  if n.researching is not null then
    select * into v_tech from game.techs where id = n.researching;
    v_left := v_tech.cost - n.research_progress;
    v_done := v_bank >= v_left;
  end if;
  update game.nations set
    treasury = v_treasury,
    manpower = least((e ->> 'manpower_cap')::bigint, manpower + round((e ->> 'manpower')::numeric * dt)::bigint),
    research_bank = case when n.researching is null then v_bank when v_done then v_bank - v_left else 0 end,
    research_progress = case when n.researching is null then research_progress when v_done then 0 else research_progress + v_bank end,
    researching = case when v_done then null else researching end,
    stability = greatest(0, least(100, stability + ((e ->> 'stability_target')::numeric - stability) * least(1, dt / 2))),
    exhaustion = greatest(0, least(100, exhaustion + case when (e ->> 'wars')::int > 0 then 2 * (e ->> 'wars')::int else -4 end * dt)),
    income_h = (e ->> 'gross')::bigint,
    upkeep_h = (e ->> 'upkeep_units')::bigint + (e ->> 'upkeep_buildings')::bigint,
    last_econ_at = now()
  where id = p_id;
  if v_done then
    insert into game.nation_techs (nation_id, tech) values (p_id, v_tech.id) on conflict do nothing;
    perform game.tell(p_id, 'nation', 'Research complete: ' || v_tech.name, v_tech.body, jsonb_build_object('tech', v_tech.id));
    perform game.leader_xp(p_id, 100 + v_tech.cost / 10, 'Research: ' || v_tech.name, 'techs');
  end if;
end $$;
create or replace function game.world_stage(p_stage text) returns void
language plpgsql set search_path = game, pg_temp as $$
declare
  v_id text;
  q game.recruit_queue;
  b record;
  v_mid bigint;
  w record;
  v_home text;
begin
  if p_stage = 'training' then
    for q in select * from game.recruit_queue where ready_at <= now() order by ready_at loop
      v_home := case when (select controller_id from game.territories where id = q.territory_id) = q.nation_id then q.territory_id
                     else (select id from game.territories where controller_id = q.nation_id order by (id = q.nation_id) desc limit 1) end;
      if v_home is not null then perform game.garrison_add(v_home, q.nation_id, q.unit, q.qty); end if;
      delete from game.recruit_queue where id = q.id;
    end loop;
  elsif p_stage = 'construction' then
    for b in update game.facilities set level = target, target = null, ready_at = null
              where ready_at <= now() and target is not null returning territory_id, kind, level loop
      v_id := (select owner_id from game.territories where id = b.territory_id);
      perform game.leader_xp(v_id, 40 * b.level, 'Built ' || (select name from game.facility_types where id = b.kind), 'buildings');
      perform game.tell(v_id, 'nation', format('%s level %s finished', (select name from game.facility_types where id = b.kind), b.level),
        'In ' || (select name from game.territories where id = b.territory_id) || '.');
    end loop;
  elsif p_stage = 'arrivals' then
    for v_mid in select id from game.movements where status = 'moving' and arrive_at <= now() order by arrive_at loop
      begin
        perform game.arrive(v_mid);
      exception when others then
        raise warning 'arrival % failed: %', v_mid, sqlerrm;
        update game.movements set status = 'done', result = jsonb_build_object('error', sqlerrm) where id = v_mid;
      end;
    end loop;
    delete from game.movements where status = 'done' and arrive_at < now() - interval '1 day';
  elsif p_stage = 'wars' then
    for w in select id, started_at from game.wars where status = 'active' loop
      update game.wars g set score = x.s from (select game.war_score(w.id) s) x where g.id = w.id and g.score is distinct from x.s;
      if w.started_at < now() - interval '7 days' then
        perform game.end_war(w.id, 'white', null, 'Exhausted, both sides went home');
      end if;
    end loop;
  elsif p_stage = 'revolts' then
    for b in select t.id, t.owner_id, t.controller_id, t.name from game.territories t join game.nations c on c.id = t.controller_id
              where t.controller_id <> t.owner_id
                and not exists (select 1 from game.garrisons g where g.territory_id = t.id and g.nation_id = t.controller_id and g.qty > 0)
                and (c.stability < 35 or t.occupied_at < now() - interval '48 hours') loop
      perform game.nation_revive(b.owner_id);
      update game.territories set controller_id = owner_id, occupied_at = null where id = b.id;
      perform game.news('revolt', format('%s rises up against %s', b.name, game.nation_name(b.controller_id)), null, array[b.owner_id, b.controller_id]);
    end loop;
  elsif p_stage = 'diplomacy' then
    if extract(minute from now())::int % 10 = 0 then
      update game.relations r set score = score * 0.97,
        rival_a = rival_a and denounced_at > now() - interval '24 hours',
        rival_b = rival_b and denounced_at > now() - interval '24 hours'
       where not game.at_war(r.a, r.b);
      delete from game.relations where abs(score) < 0.5 and not rival_a and not rival_b;
    end if;
    update game.diplo_offers set status = 'expired' where status = 'open' and expires_at < now();
    delete from game.treaties where until < now();
  elsif p_stage = 'scores' then
    if extract(minute from now())::int % 5 = 0 then perform game.world_scores(); end if;
  elsif p_stage = 'away' then
    if extract(minute from now())::int = 41 then
      for w in select n.id, n.name, n.leader_id from game.nations n join game.players p on p.id = n.leader_id
                where p.last_seen_at < now() - interval '14 days' loop
        update game.nations set leader_id = null, leader_since = null where id = w.id;
        perform game.notify(w.leader_id, 'nation', 'You were away, so the AI now runs ' || w.name, 'Pick a country when you are back.');
        perform game.news('leader', w.name || '''s leader has gone quiet', 'The civil service (the AI) is running the country.', array[w.id]);
      end loop;
    end if;
  end if;
end $$;
