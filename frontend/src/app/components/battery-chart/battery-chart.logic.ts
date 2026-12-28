/**
 * Pure presentation logic for the battery chart, extracted from the canvas
 * component so it can be unit-tested without a DOM/canvas. The component does
 * only the drawing; everything that can be *wrong* (the x-axis span, which
 * reading the "NN%" marker shows) lives here.
 */
import type { BatteryForecast, BatterySample } from "../../services/health.service";

export interface BatteryXRange {
	/** Timestamp (epoch seconds) of the first sample — the chart's left edge. */
	firstTs: number;
	/** Timestamp of the last sample — the right edge (the day-end anchor when
	 *  the series was extended across midnight). */
	lastTs: number;
	/** `lastTs - firstTs`, floored to 1 so a single-sample day never divides by
	 *  zero in the x-position mapping. */
	totalDuration: number;
}

/**
 * The horizontal span covering ALL series (phone + watch), so both plot on a
 * shared time axis. Empty series are ignored; null when every series is empty.
 * Each series is assumed sorted ascending by `ts` (as the server emits them).
 */
export function batteryXRangeMulti(series: readonly (readonly BatterySample[])[]): BatteryXRange | null {
	let firstTs = Number.POSITIVE_INFINITY;
	let lastTs = Number.NEGATIVE_INFINITY;
	for (const s of series) {
		if (s.length === 0) continue;
		firstTs = Math.min(firstTs, s[0].ts);
		lastTs = Math.max(lastTs, s[s.length - 1].ts);
	}
	if (!Number.isFinite(firstTs)) return null;
	return { firstTs, lastTs, totalDuration: lastTs - firstTs || 1 };
}

/** The reading the end-of-line dot + "NN%" label marks: the last sample (the
 *  day-end value once the series is extended across midnight), or null. */
export function batteryMarker(battery: readonly BatterySample[]): BatterySample | null {
	return battery.length > 0 ? battery[battery.length - 1] : null;
}

/** A reading older than this is said with its time. */
const STALE_AFTER_S = 3600;

/** An instant as the forecast says it: the time on the day of `nowTs`, with the
 *  weekday within a week, else the date. */
function whenLabel(ts: number, nowTs: number, tz: string): string {
	const day = (t: number) => new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(new Date(t * 1000));
	const time = new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(
		new Date(ts * 1000),
	);
	if (day(ts) === day(nowTs)) return time;
	if (ts - nowTs < 6 * 86_400) {
		const wd = new Intl.DateTimeFormat("en-GB", { timeZone: tz, weekday: "short" }).format(new Date(ts * 1000));
		return `${wd} ${time}`;
	}
	return new Intl.DateTimeFormat("en-GB", { timeZone: tz, day: "numeric", month: "short" }).format(new Date(ts * 1000));
}

/** The line under the battery legend for one device: what it says, and the
 *  range apart, as a narrow screen wraps before the range rather than inside
 *  it. Null when there is nothing to say beyond what the chart shows. */
export function forecastLine(
	name: string,
	f: BatteryForecast | null,
	nowTs: number,
	tz: string,
): { text: string; range: string | null } | null {
	if (f === null) return null;
	const level = `${name} ${Math.round(f.level)}%`;
	const asOf = nowTs - f.atTs > STALE_AFTER_S ? ` (at ${whenLabel(f.atTs, nowTs, tz)})` : "";
	if (f.state === "charging") return { text: `${level}${asOf} · charging`, range: null };
	if (f.state === "full") return { text: `${level}${asOf} · full`, range: null };
	if (f.emptyAt === null) return null;
	const range = f.low !== null && f.high !== null ? `(${whenLabel(f.low, nowTs, tz)}–${whenLabel(f.high, nowTs, tz)})` : null;
	return { text: `${level}${asOf} · until ~${whenLabel(f.emptyAt, nowTs, tz)}`, range };
}
