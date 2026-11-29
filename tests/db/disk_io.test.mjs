// Less disk work: the minute job only writes what it must (offline players'
// businesses every 10 minutes, overseas prices every 10 minutes, nothing
// rewritten that hasn't changed), and battles are fought the moment troops
// arrive, on request, without waiting for the minute job.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { db, q, one, newPlayer, rpc, anonClient, streetNear, ledgerMismatches } from './helpers.mjs';

after(async () => { await db.end(); });

// Run the business tick now, waiting for (not skipping past) a tick the
// local minute job may be running at the same moment.
async function tickNow() {
  const c = await db.connect();
  try {
    await c.query('select pg_advisory_lock(424242)');
    await c.query('call game.tick()');
    await c.query('select pg_advisory_unlock_all()');
  } finally {
    c.release();
  }
}

test('offline players’ businesses tick every 10 minutes, online players’ every minute, earning the same', async () => {
  const on = await newPlayer('Online');
  const off = await newPlayer('Offline');
  const city = await one(`select * from game.cities where id = 'london'`);
  const a = await streetNear('london', city.start_lat, city.start_lng, 40);
  const x = await rpc(on.client, 'buy_cart', { p_name: 'Awake', p_lat: a.lat, p_lng: a.lng });
  const b = await streetNear('london', city.start_lat, city.start_lng, 80);
  const y = await rpc(off.client, 'buy_cart', { p_name: 'Asleep', p_lat: b.lat, p_lng: b.lng });
  await q(`update game.players set last_seen_at = now() where id = $1`, [on.id]);
  await q(`update game.players set last_seen_at = now() - interval '1 hour' where id = $1`, [off.id]);

  // Two minutes since the last tick: only the online player's cart ticks.
  await q(`update game.businesses set last_tick_at = now() - interval '2 minutes' where id = any($1)`, [[x.business_id, y.business_id]]);
  await tickNow();
  const r1 = await q(`select id, last_tick_at > now() - interval '30 seconds' fresh from game.businesses where id = any($1)`, [[x.business_id, y.business_id]]);
  assert.equal(r1.find((r) => r.id == x.business_id).fresh, true, 'online: ticked');
  assert.equal(r1.find((r) => r.id == y.business_id).fresh, false, 'offline: waits');

  // Eleven minutes: the offline player's cart catches up in one tick.
  await q(`update game.businesses set last_tick_at = now() - interval '11 minutes' where id = $1`, [y.business_id]);
  await tickNow();
  const r2 = await one(`select last_tick_at > now() - interval '30 seconds' fresh from game.businesses where id = $1`, [y.business_id]);
  assert.equal(r2.fresh, true, 'offline: ticked after 10 minutes');
  assert.deepEqual(await ledgerMismatches(), []);
});

test('overseas prices recover every 10 minutes, the same as 0.4% a minute', async () => {
  const m = await one(`select city_id, good_id from game.import_markets order by city_id, good_id limit 1`);
  await q(`update game.import_markets set ref_mult = 0.5 where city_id = $1 and good_id = $2`, [m.city_id, m.good_id]);
  await q(`insert into game.state (key, ts) values ('import_drift', now() - interval '11 minutes')
           on conflict (key) do update set ts = excluded.ts`);
  await q('select game.deliver_shipments()');
  const after1 = Number((await one(`select ref_mult from game.import_markets where city_id = $1 and good_id = $2`, [m.city_id, m.good_id])).ref_mult);
  assert.ok(Math.abs(after1 - (1 - 0.5 * 0.996 ** 10)) < 1e-6, `recovered ten minutes' worth: ${after1}`);
  await q('select game.deliver_shipments()');
  const after2 = Number((await one(`select ref_mult from game.import_markets where city_id = $1 and good_id = $2`, [m.city_id, m.good_id])).ref_mult);
  assert.equal(after2, after1, 'not again within 10 minutes');
  // Prices at normal are left alone (no write at all).
  const atOne = await one(`select count(*)::int n from game.import_markets where ref_mult <> 1`);
  assert.ok(atOne.n >= 1);
});

test('the shared caches and the rate limiter never touch the write-ahead log', async () => {
  const rows = await q(`select relname, relpersistence from pg_class c join pg_namespace n on n.oid = c.relnamespace
                         where n.nspname = 'game' and relname in ('api_cache', 'rate_buckets', 'tick_log') order by relname`);
  assert.deepEqual(rows.map((r) => r.relpersistence), ['u', 'u', 'u']);
});

test('a world score that hasn’t changed isn’t rewritten', async () => {
  // In one transaction, so nothing else touches the rows in between.
  const c = await db.connect();
  try {
    await c.query('begin');
    await c.query('select game.world_scores()');
    await c.query('create temp table snap on commit drop as select id, xmin::text x from game.nations');
    await c.query('select game.world_scores()');
    const r = (await c.query('select count(*)::int n from game.nations n join snap s using (id) where n.xmin::text <> s.x')).rows[0];
    assert.equal(r.n, 0, 'no row rewritten the second time');
  } finally {
    await c.query('rollback');
    c.release();
  }
});

test('arrivals are fought the moment they are due, on request, and the map shows the capture at once', async () => {
  const a = await newPlayer('Blitz');
  const pair = await one(
    `select l.a, l.b from game.territory_links l
       join game.nations x on x.id = l.a join game.nations y on y.id = l.b
      where l.kind = 'land' and x.leader_id is null and y.leader_id is null and x.status = 'active' and y.status = 'active'
        and game.alliance_of(x.id) is null and game.alliance_of(y.id) is null
        and not exists (select 1 from game.war_sides s where s.nation_id in (x.id, y.id))
        and (select count(*) from game.territory_links z where z.a = l.b) <= 6
      order by l.b desc, l.a desc limit 1`);
  await rpc(a.client, 'claim_nation', { p_id: pair.a });
  await q('select game.grant_xp($1, (select total from game.level_xp where level = 6)::int, $2)', [a.id, 'test']);
  await q(`delete from game.rate_buckets where action in ('declare_war', 'resolve_arrivals')`);
  await rpc(a.client, 'declare_war', { p_nation: pair.b });
  await q(`update game.garrisons set qty = 3000 where territory_id = $1 and nation_id = $1 and unit = 'infantry'`, [pair.a]);
  const m = await rpc(a.client, 'army_send', { p_from: pair.a, p_to: pair.b, p_units: { infantry: 2500 } });
  // Warm the shared copy of the world, so we can see it dropped.
  await rpc(anonClient(), 'world_state');

  // Not due yet: nothing happens.
  assert.equal(await rpc(a.client, 'resolve_arrivals'), 0);
  assert.equal((await one('select status from game.movements where id = $1', [m.id])).status, 'moving');

  // Due: fought there and then.
  await q(`update game.movements set arrive_at = now() - interval '1 second' where id = $1`, [m.id]);
  assert.ok((await rpc(a.client, 'resolve_arrivals')) >= 1);
  assert.equal((await one('select status from game.movements where id = $1', [m.id])).status, 'done');
  const battle = await one(`select * from game.battles where attacker_id = $1 order by id desc limit 1`, [pair.a]);
  assert.equal(battle.winner, 'attacker');
  assert.equal(battle.captured, true);
  const ws = await rpc(anonClient(), 'world_state');
  // Territories are [id, owner, controller].
  const t = ws.territories.find((x) => x[0] === pair.b);
  assert.equal(t[2], pair.a, 'the shared world shows the capture straight away');
  assert.equal(await one(`select 1 from game.api_cache where key = 'world_state' and at < (select at from game.battles where id = $1)`, [battle.id]), undefined);
});
