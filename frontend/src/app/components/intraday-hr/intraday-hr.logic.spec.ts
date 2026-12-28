import { describe, expect, it } from "vitest";
import type { HeartRatePoint } from "../../services/health.service";
import { heartRateLine } from "./intraday-hr.logic";

const T0 = Date.parse("2026-02-10T06:00:00Z");
const MINUTE = 60_000;

/** A sample every ten seconds over the minutes from `from` to `to`. */
const worn = (from: number, to: number): HeartRatePoint[] =>
  Array.from({ length: (to - from) * 6 }, (_, i) => ({
    ts_utc: new Date(T0 + from * MINUTE + i * 10_000).toISOString(),
    utc_offset_min: "0",
    bpm: 60,
  }));

describe("heartRateLine", () => {
  it("lies on the instants, so an hour is as wide where the watch sampled less", () => {
    const line = heartRateLine([...worn(0, 60), ...worn(60, 120).filter((_, i) => i % 3 === 0)]);
    expect(line[0].x).toBe(T0);
    expect(line[line.length - 1].x).toBe(T0 + 120 * MINUTE - 30_000);
    expect(line.every((p) => Number.isFinite(p.y))).toBe(true);
  });

  it("breaks where the watch was off", () => {
    const line = heartRateLine([...worn(0, 60), ...worn(180, 240)]);
    const breaks = line.filter((p) => Number.isNaN(p.y));
    expect(breaks).toHaveLength(1);
    expect(breaks[0].x).toBe(T0 + 180 * MINUTE);
  });
});
