import { DOCUMENT, Injectable, computed, inject, signal } from "@angular/core";
import type { Tick } from "./time-utils";

/** What the charts draw with. A canvas takes nothing from the stylesheet, so the
 *  light page's colours and the dark one's are told apart here. */
export interface ChartColours {
  /** The page's ink, this much of it: grid lines, axis figures. */
  ink(alpha: number): string;
  /** A measured line over the speed chart's coloured bands. */
  readonly line: string;
  readonly primary: string;
  readonly red: string;
  readonly blue: string;
  readonly deepBlue: string;
  /** Deep sleep as a line: on the dark page its navy is too dark to be one. */
  readonly deepBlueLine: string;
  readonly purple: string;
  readonly amber: string;
  readonly green: string;
  /** The hypnogram's bars, by the lane they lie in. */
  readonly stages: { readonly awake: string; readonly rem: string; readonly light: string; readonly deep: string };
}

const DARK: ChartColours = {
  ink: (alpha) => `rgba(255, 255, 255, ${alpha})`,
  line: "#e2e8f0",
  primary: "#7c3aed",
  red: "#ef4444",
  blue: "#3b82f6",
  deepBlue: "#1e3a5f",
  deepBlueLine: "#4a6fa5",
  purple: "#8b5cf6",
  amber: "#f59e0b",
  green: "#22c55e",
  stages: { awake: "#f472b6", rem: "#67e8f9", light: "#60a5fa", deep: "#a78bfa" },
};

/** The same hues, deep enough to read on white. */
const LIGHT: ChartColours = {
  // Black on white needs more of itself than white on black to read the same.
  ink: (alpha) => `rgba(0, 0, 0, ${Math.min(1, alpha * 1.3)})`,
  line: "#334155",
  primary: "#7c3aed",
  red: "#dc2626",
  blue: "#2563eb",
  deepBlue: "#1e3a5f",
  deepBlueLine: "#1e3a5f",
  purple: "#8b5cf6",
  amber: "#b45309",
  green: "#16a34a",
  stages: { awake: "#db2777", rem: "#0891b2", light: "#2563eb", deep: "#7c3aed" },
};

/** Alpha of the Chart.js charts' grid lines and axis figures. */
export const GRID = 0.06;
export const TICK = 0.5;

/** The strip under a canvas chart that holds its times (px). */
export const TIMES_H = 22;

/** Write the times under a canvas chart `width` wide, each centred where it lies; one the
 *  edge would cut is left out. */
export function drawTimes(ctx: CanvasRenderingContext2D, ticks: readonly Tick[], xPos: (at: number) => number, width: number, bottom: number): void {
  ctx.textAlign = "center";
  for (const { at, label } of ticks) {
    const x = xPos(at);
    const half = ctx.measureText(label).width / 2;
    if (x >= half && x <= width - half) ctx.fillText(label, x, bottom - 5);
  }
}

/** Light or dark as the page is. A chart that reads `colours` in its effect is
 *  drawn again when the phone switches: nothing else repaints a canvas. */
@Injectable({ providedIn: "root" })
export class ChartTheme {
  private readonly dark = signal(true);
  readonly colours = computed(() => (this.dark() ? DARK : LIGHT));

  constructor() {
    const view = inject(DOCUMENT).defaultView;
    // jsdom, where the unit tests run, has none.
    if (typeof view?.matchMedia !== "function") return;
    const query = view.matchMedia("(prefers-color-scheme: dark)");
    this.dark.set(query.matches);
    query.addEventListener("change", (e) => this.dark.set(e.matches));
  }
}

/** A colour of the palette, this much of it: the fill under a line, a band. */
export function faded(hex: string, alpha: number): string {
  const channel = (at: number): number => Number.parseInt(hex.slice(at, at + 2), 16);
  return `rgba(${channel(1)}, ${channel(3)}, ${channel(5)}, ${alpha})`;
}

/** The reader's calendar day of an instant, `YYYY-MM-DD` from local fields.
 *  Not `toISOString().slice(0, 10)`: that is the UTC day, a day behind between
 *  midnight and 01:00 BST, so "today" and a late weigh-in landed on the wrong day. */
export function localDay(at: Date): string {
  const y = at.getFullYear();
  const m = String(at.getMonth() + 1).padStart(2, "0");
  const d = String(at.getDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}

/** A row's date as an axis says it. It arrives as UTC's midnight, which west of
 *  Greenwich is still the day before. */
export function formatDay(date: string): string {
  return new Date(date).toLocaleDateString("en", { month: "short", day: "numeric", timeZone: "UTC" });
}
