import type { HeartRatePoint } from "../../services/health.service";

/** The watch samples every few seconds: silent this long, it was off. */
const OFF_MS = 5 * 60_000;
/** One sample in so many is drawn, and the last. */
const DRAWN = 5;

/** The day's line over the instants, with a point of no value where the watch was off. */
export function heartRateLine(points: readonly HeartRatePoint[]): { x: number; y: number }[] {
  const line: { x: number; y: number }[] = [];
  let before = Number.POSITIVE_INFINITY;
  points.forEach((p, i) => {
    const x = Date.parse(p.ts_utc);
    const back = x - before > OFF_MS;
    if (back) line.push({ x, y: Number.NaN });
    if (back || i % DRAWN === 0 || i === points.length - 1) line.push({ x, y: p.bpm });
    before = x;
  });
  return line;
}
