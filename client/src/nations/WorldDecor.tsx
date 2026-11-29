// The zoomed-out world's finishing touches, on the city map:
//   * the page behind the map turns to sea when you zoom out, so the map's
//     square edges simply vanish, and the screen's edges are feathered into
//     it. Both are drawn on the screen, not on the map, so they hold still
//     however the camera tilts or turns;
//   * a "you are here" marker on your city, so you always know where to
//     zoom back in. Tap it to fly home.
import { useEffect, useRef } from 'react';
import maplibregl from 'maplibre-gl';
import { useWorldView, WORLD_ZOOM } from './worldView';

// How strongly the screen's edges are feathered into the sea at a zoom.
export const vignetteAt = (z: number) => Math.max(0, Math.min(1, (4.5 - z) / 2));

export function WorldDecor({ home, name, onHome }: { home: [number, number]; name: string; onHome: () => void }) {
  const map = useWorldView((s) => s.map);
  const edge = useRef<HTMLDivElement>(null);
  const onHomeRef = useRef(onHome);
  onHomeRef.current = onHome;
  useEffect(() => {
    if (!map) return;
    const el = document.createElement('button');
    el.className = 'here-marker';
    el.setAttribute('aria-label', `You are here: ${name}. Tap to zoom back in.`);
    const dot = document.createElement('span');
    dot.className = 'here-dot';
    const label = document.createElement('span');
    label.className = 'here-label';
    label.textContent = `You are here · ${name}`;
    el.append(dot, label);
    el.addEventListener('click', (e) => {
      e.stopPropagation();
      onHomeRef.current();
    });
    const marker = new maplibregl.Marker({ element: el, anchor: 'bottom' }).setLngLat(home).addTo(map);
    let raf = 0;
    const update = () => {
      raf = 0;
      const z = map.getZoom();
      el.style.display = z < WORLD_ZOOM - 0.4 ? '' : 'none';
      map.getContainer().classList.toggle('world-out', z < WORLD_ZOOM - 2);
      const d = edge.current;
      if (!d) return;
      const v = vignetteAt(z);
      d.style.opacity = String(v);
      d.style.display = v > 0 ? '' : 'none';
    };
    const schedule = () => {
      if (!raf) raf = requestAnimationFrame(update);
    };
    map.on('move', schedule);
    map.on('resize', schedule);
    update();
    return () => {
      cancelAnimationFrame(raf);
      map.off('move', schedule);
      map.off('resize', schedule);
      marker.remove();
      map.getContainer().classList.remove('world-out');
    };
  }, [map, home[0], home[1], name]);
  return <div ref={edge} className="world-vignette" aria-hidden style={{ display: 'none' }} />;
}
