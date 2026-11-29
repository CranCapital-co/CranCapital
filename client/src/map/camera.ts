// Camera rules for the one map that shows both your city and the world.
//
//  * Tilt eases off as you zoom out. The world map is flat, and a tilted
//    world shows its square edges and the empty sky behind them. Tilt that
//    was taken away comes back when you zoom into the city again.
//  * Only your city has street-level map. Away from it you can zoom in as far
//    as the world map has detail for, and no further. Pan away from the city
//    while zoomed in and the camera eases out, so some of the city is always
//    on screen (instead of an empty background).
//  * The game's own flights (to a building, home, the world) go where
//    they're sent.
import type { Map as MLMap } from 'maplibre-gl';

export const MAX_ZOOM = 19.5;
// Deepest zoom away from your city: the countries still look sharp here.
export const WORLD_DETAIL_ZOOM = 5.5;

// The most tilt allowed at a zoom: none over the whole world, a little over
// a region, full tilt from city level.
export function pitchCap(z: number, max: number) {
  if (z <= 3) return 0;
  if (z <= 7) return ((z - 3) / 4) * 35;
  if (z >= 12) return max;
  return 35 + ((z - 7) / 5) * (max - 35);
}

// The deepest zoom with the camera centred here: anything over the city
// (and its margin of street map), then less the further away you are, so
// the city stays within the screen. `minSide` is the screen's shorter side.
export function zoomCap(lng: number, lat: number, b: [number, number, number, number], minSide: number) {
  const k = Math.max(0.2, Math.cos((lat * Math.PI) / 180));
  const dx = Math.max(0, b[0] - lng, lng - b[2]) * 111.32 * k;
  const dy = Math.max(0, b[1] - lat, lat - b[3]) * 110.57;
  const d = Math.hypot(dx, dy); // km from the edge of the city's map
  if (d <= 0) return MAX_ZOOM;
  // Half the screen covers 1.5 d at this zoom.
  const z = Math.log2((minSide * 26.09 * k) / d);
  return Math.max(WORLD_DETAIL_ZOOM, Math.min(MAX_ZOOM, z));
}

export function installCameraRules(map: MLMap, cityBounds: [number, number, number, number], fullPitch: number) {
  let flying = false;
  let wanted = 0; // tilt the cap took away, to give back on the way in
  const apply = () => {
    const z = map.getZoom();
    const pc = pitchCap(z, fullPitch);
    const p = map.getPitch();
    if (pc < p - 0.5 && !flying) wanted = Math.max(wanted, p);
    // Setting the limits clamps the camera quietly, without stopping a pinch
    // or a flight in progress.
    if (Math.abs(map.getMaxPitch() - pc) > 0.2) map.setMaxPitch(pc);
    if (flying) return;
    const c = map.getCenter();
    const el = map.getContainer();
    const zc = zoomCap(c.lng, c.lat, cityBounds, Math.max(320, Math.min(el.clientWidth, el.clientHeight)));
    if (Math.abs(map.getMaxZoom() - zc) > 0.01) map.setMaxZoom(zc);
  };
  // Our own camera moves (no event data; the map's own gestures and buttons
  // pass theirs) may go anywhere: lift the zoom limit until they end.
  for (const name of ['flyTo', 'easeTo', 'jumpTo'] as const) {
    const orig = (map as any)[name].bind(map);
    (map as any)[name] = (options: any, eventData?: any) => {
      if (!eventData) {
        flying = true;
        if (map.getMaxZoom() < MAX_ZOOM) map.setMaxZoom(MAX_ZOOM);
      }
      return orig(options, eventData);
    };
  }
  map.on('move', apply);
  map.on('moveend', () => {
    const mine = flying;
    flying = false;
    apply();
    // Zoomed back into the city: give back the tilt the cap took.
    if (!mine && wanted > 0) {
      const target = Math.min(wanted, pitchCap(map.getZoom(), fullPitch));
      if (map.getZoom() >= 13 && target > map.getPitch() + 2) {
        wanted = 0;
        map.easeTo({ pitch: target, duration: 500 });
      }
    }
  });
  // Tilting by hand: that's the tilt you want now.
  map.on('pitchstart', (e: any) => {
    if (e?.originalEvent) wanted = 0;
  });
  apply();
}
