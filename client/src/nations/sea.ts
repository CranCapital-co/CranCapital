// Sea lanes on the map. The grid (public/world/sea.bin.gz, built by
// tools/world/sea.mjs) loads once; routes are worked out a few at a time
// between frames (each takes a few tens of milliseconds) and kept.
import { decodeGrid, coastCells, search, cellsTo, polyline, nearestSea, cellLng, cellLat, km, GW, GH, type SeaGrid } from './searoute';

type Line = [number, number][];
let gridP: Promise<SeaGrid | null> | null = null;
let grid: SeaGrid | null = null;
export const seaGrid = () => grid;

async function gunzip(b: Uint8Array): Promise<Uint8Array> {
  if (b[0] !== 0x1f || b[1] !== 0x8b) return b;
  if (typeof DecompressionStream !== 'undefined') {
    return new Uint8Array(await new Response(new Blob([b as BlobPart]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer());
  }
  const { gunzipSync } = await import('three/examples/jsm/libs/fflate.module.js');
  return gunzipSync(b);
}

export function loadSea(): Promise<SeaGrid | null> {
  if (!gridP) {
    gridP = fetch(`${import.meta.env.BASE_URL}world/sea.bin.gz`)
      .then((r) => (r.ok ? r.arrayBuffer() : Promise.reject(new Error(`sea grid: HTTP ${r.status}`))))
      .then((b) => gunzip(new Uint8Array(b)))
      .then((b) => (grid = decodeGrid(b)))
      .catch(() => {
        gridP = null;
        return null;
      });
  }
  return gridP;
}

const lanes = new Map<string, Line | null>();
const queue: { key: string; run: () => Line | null }[] = [];
let pumping = false;
function pump() {
  if (pumping) return;
  pumping = true;
  const step = () => {
    const t0 = performance.now();
    while (queue.length && performance.now() - t0 < 14) {
      const j = queue.shift()!;
      if (!lanes.has(j.key)) {
        try {
          lanes.set(j.key, j.run());
        } catch {
          lanes.set(j.key, null);
        }
      }
    }
    if (queue.length) setTimeout(step, 40);
    else pumping = false;
  };
  setTimeout(step, 0);
}
function lane(key: string, run: () => Line | null): Line | null | undefined {
  if (!grid) {
    loadSea();
    return undefined;
  }
  if (lanes.has(key)) return lanes.get(key)!;
  if (!queue.some((q) => q.key === key)) queue.push({ key, run });
  pump();
  return undefined;
}
const blockedTags = (g: SeaGrid, avoid: string[]) => new Set(avoid.map((w) => g.waterways.indexOf(w) + 1).filter((t) => t > 0));

// Between two countries' coasts (fleets). undefined while being worked out,
// null if there's no way by sea.
export function countryLane(from: string, fromNear: [number, number], to: string, toNear: [number, number], avoid: string[] = []): Line | null | undefined {
  const key = `c:${from}>${to}|${[...avoid].sort().join(',')}`;
  return lane(key, () => {
    const g = grid!;
    const blocked = blockedTags(g, avoid);
    const a = coastCells(g, from, fromNear);
    const b = coastCells(g, to, toNear);
    if (!a.length || !b.length) return null;
    const { reached, s } = search(g, a, b, blocked);
    return reached < 0 ? null : polyline(g, cellsTo(s, reached), blocked);
  });
}

// The sea next to a port city: its country's coast nearest the city.
function portCell(g: SeaGrid, country: string | null, pt: [number, number]): number {
  if (country) {
    const cells = coastCells(g, country);
    let best = -1;
    let bd = Infinity;
    for (const c of cells) {
      const d = km(pt, [cellLng(c), cellLat(c)]);
      if (d < bd) {
        bd = d;
        best = c;
      }
    }
    if (best >= 0 && bd < 1500) return best;
  }
  return nearestSea(g, pt[0], pt[1]);
}

// Between two port cities (cargo ships).
export function portLane(fromPt: [number, number], fromT: string | null, toPt: [number, number], toT: string | null, avoid: string[] = []): Line | null | undefined {
  const key = `p:${fromPt.join(',')}>${toPt.join(',')}|${[...avoid].sort().join(',')}`;
  return lane(key, () => {
    const g = grid!;
    const blocked = blockedTags(g, avoid);
    const a = portCell(g, fromT, fromPt);
    const b = portCell(g, toT, toPt);
    if (a < 0 || b < 0) return null;
    const { reached, s } = search(g, [a], [b], blocked);
    return reached < 0 ? null : polyline(g, cellsTo(s, reached), blocked);
  });
}

// Where a country's fleets lie at anchor: its coast nearest its centre.
const docks = new Map<string, [number, number] | null>();
export function dockPoint(country: string, near: [number, number]): [number, number] | null {
  if (!grid) return null;
  const hit = docks.get(country);
  if (hit !== undefined) return hit;
  const cells = coastCells(grid, country, near);
  let best = -1;
  let bd = Infinity;
  for (const c of cells) {
    const d = km(near, [cellLng(c), cellLat(c)]);
    if (d < bd) {
      bd = d;
      best = c;
    }
  }
  const p: [number, number] | null = best >= 0 ? [cellLng(best), cellLat(best)] : null;
  docks.set(country, p);
  return p;
}

// The part of a lane out at sea: without the short stubs that join it to
// the coastline, so a ship setting out or arriving never sits on the shore.
export function atSea(line: [number, number][]): [number, number][] {
  const deg = (a: [number, number], b: [number, number]) => Math.hypot(a[0] - b[0], a[1] - b[1]);
  let a = 0;
  let b = line.length;
  if (b > 2 && deg(line[0], line[1]) < 0.2) a = 1;
  if (b - a > 2 && deg(line[b - 2], line[b - 1]) < 0.2) b -= 1;
  return a === 0 && b === line.length ? line : line.slice(a, b);
}

// Where a country's fleets ride at anchor: open water off its coast nearest
// its centre, one spot per group (yours, allies', enemies'), each a sea cell
// with water all round it, never on the land.
const spots = new Map<string, [number, number][]>();
export function dockSpots(country: string, near: [number, number], n: number): [number, number][] {
  const g = grid;
  if (!g) return [];
  const key = `${country}:${n}`;
  const hit = spots.get(key);
  if (hit) return hit;
  const coast = coastCells(g, country, near);
  let c0 = -1;
  let bd = Infinity;
  for (const c of coast) {
    const d = km(near, [cellLng(c), cellLat(c)]);
    if (d < bd) {
      bd = d;
      c0 = c;
    }
  }
  const out: [number, number][] = [];
  if (c0 < 0) {
    spots.set(key, out);
    return out;
  }
  // Sea cells within a few cells of the dock, by how far out they are.
  const depth = new Map<number, number>([[c0, 0]]);
  const queue = [c0];
  while (queue.length) {
    const c = queue.shift()!;
    const d = depth.get(c)!;
    if (d >= 6) continue;
    const x = c % GW;
    const y = (c / GW) | 0;
    for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) {
      const ny = y + dy;
      if (ny < 0 || ny >= GH) continue;
      const j = ny * GW + ((x + dx + GW) % GW);
      if (g.water[j] && !depth.has(j)) {
        depth.set(j, d + 1);
        queue.push(j);
      }
    }
  }
  const open = (c: number) => {
    const x = c % GW;
    const y = (c / GW) | 0;
    let w = 0;
    for (let dy = -1; dy <= 1; dy++)
      for (let dx = -1; dx <= 1; dx++) {
        const ny = y + dy;
        if (ny >= 0 && ny < GH && g.water[ny * GW + ((x + dx + GW) % GW)]) w++;
      }
    return w; // 9: water all round
  };
  const ranked = [...depth.entries()]
    .map(([c, d]) => ({ c, score: (open(c) === 9 ? 10 : open(c)) - d * 1.5 }))
    .sort((a, b) => b.score - a.score);
  const picked: number[] = [];
  for (const { c } of ranked) {
    if (picked.length >= n) break;
    const x = c % GW;
    const y = (c / GW) | 0;
    if (picked.some((p) => Math.max(Math.abs((p % GW) - x), Math.abs(((p / GW) | 0) - y)) < 2)) continue;
    picked.push(c);
  }
  for (const c of picked) out.push([cellLng(c), cellLat(c)]);
  spots.set(key, out);
  return out;
}
