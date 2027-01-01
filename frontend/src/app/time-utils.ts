/**
 * Format a Date as YYYY-MM-DD in a specific timezone.
 * Uses Intl.DateTimeFormat so it works correctly regardless of the system timezone.
 */
export function formatDateInTz(d: Date, tz?: string): string {
  const opts: Intl.DateTimeFormatOptions = {
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  };
  if (tz) opts.timeZone = tz;

  const parts = new Intl.DateTimeFormat("en-CA", opts).formatToParts(d);
  const year = parts.find(p => p.type === "year")!.value;
  const month = parts.find(p => p.type === "month")!.value;
  const day = parts.find(p => p.type === "day")!.value;
  return `${year}-${month}-${day}`;
}

/** Get the browser's IANA timezone name */
export function browserTimezone(): string {
  return Intl.DateTimeFormat().resolvedOptions().timeZone;
}

/** Today's date in the browser's timezone */
export function todayLocal(): string {
  return formatDateInTz(new Date(), browserTimezone());
}

/** How long the reader's day goes on from `now`, ms. */
export function untilMidnight(now: Date): number {
  return new Date(now.getFullYear(), now.getMonth(), now.getDate() + 1).getTime() - now.getTime();
}

/** The clock on his wall at an instant, `offsetMin` ahead of UTC there and then. A row
 *  brings its own offset: the watch tells the clock it showed, and names no zone. */
export function wallClockAt(instantMs: number, offsetMin: number): string {
  const d = new Date(instantMs + offsetMin * 60_000);
  const hh = d.getUTCHours().toString().padStart(2, "0");
  const mm = d.getUTCMinutes().toString().padStart(2, "0");
  return `${hh}:${mm}`;
}

/** The clock of a zone at an instant, the browser's own where none is named. */
export function wallClockInZone(instantMs: number, tz: string | undefined): string {
  return new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(
    new Date(instantMs),
  );
}

/** When he was last seen: the time, and the day where that is not today. */
export function seenAt(ts: number, timeZone: string | undefined, today: string): string {
  const at = new Date(ts * 1000);
  const day = formatDateInTz(at, timeZone) === today ? {} : ({ day: "numeric", month: "short" } as const);
  return at.toLocaleString("en-GB", { hour: "2-digit", minute: "2-digit", timeZone, ...day });
}

/** One of the watch's rows, in time. */
export interface Clocked {
  ts_utc: string;
  utc_offset_min: string;
}

/** His clock at an instant, by the row before it. */
export function clockAt(rows: readonly Clocked[], at: number): string {
  let lo = 0;
  let hi = rows.length;
  while (hi - lo > 1) {
    const mid = (lo + hi) >> 1;
    if (Date.parse(rows[mid].ts_utc) <= at) lo = mid;
    else hi = mid;
  }
  return rows.length === 0 ? "" : wallClockAt(at, Number(rows[lo].utc_offset_min));
}

const MINUTE_MS = 60_000;
/** What a time axis may count in, in minutes. Every zone's clock strikes the quarters
 *  when UTC's does. */
const STEPS = [15, 30, 60, 120, 180, 240, 360];
/** The room one label takes along an axis (px). */
const LABEL_PX = 40;

export interface Tick {
  at: number;
  label: string;
}

/** The round times a clock shows between two instants, as close together as an axis of
 *  so many pixels has room for. One less than a pixel before the first is on it; where
 *  the clock went back and says a time twice, the first stands. None on an axis without
 *  width, as a chart on a hidden tab has: a pixel of it lasts for ever, and so would the
 *  count. */
export function clockTicks(first: number, last: number, widthPx: number, clock: (at: number) => string): Tick[] {
  if (!(widthPx > 0)) return [];
  const pixel = (last - first) / widthPx;
  const step = STEPS.find((m) => m * MINUTE_MS >= LABEL_PX * pixel) ?? 720;
  const quarter = STEPS[0] * MINUTE_MS;
  const ticks: Tick[] = [];
  for (let at = Math.ceil((first - pixel) / quarter) * quarter; at <= last; at += quarter) {
    const label = clock(at);
    const [hour, minute] = label.split(":").map(Number);
    const near = ticks.length > 0 && at - ticks[ticks.length - 1].at < LABEL_PX * pixel;
    if ((hour * 60 + minute) % step === 0 && !near) ticks.push({ at: Math.max(at, first), label });
  }
  return ticks;
}
