import type { ActivityDay, SleepLog } from "../../services/health.service";

/**
 * Pick the entry belonging to `date` out of a rolling window of days.
 *
 * The activity / sleep endpoints return the last N days in one payload;
 * the dashboard shows exactly the selected day — never a silent fallback
 * to "the latest". An absent entry yields `null` so the card renders
 * empty, which is the correct state when a day hasn't synced yet.
 *
 * `date` is a `YYYY-MM-DD` string; the API's `date` field may carry a
 * time/zone suffix (a serialised DATE column), so we match by prefix.
 */
export function selectDayActivity(activity: readonly ActivityDay[], date: string): ActivityDay | null {
	return activity.find((a) => a.date.startsWith(date)) ?? null;
}

/**
 * Each date's night: the longest sleep marked main. A nap can carry the mark
 * too (Google's do), and is no night.
 */
export function nights(sleep: readonly SleepLog[]): SleepLog[] {
	const byDate = new Map<string, SleepLog>();
	for (const s of sleep) {
		if (!s.is_main_sleep) continue;
		const other = byDate.get(s.date);
		if (!other || s.minutes_asleep > other.minutes_asleep) byDate.set(s.date, s);
	}
	return [...byDate.values()];
}

/**
 * The day's main sleep, or `null`. Naps (`is_main_sleep === false`) are
 * never promoted to the summary card — only the night's main sleep
 * counts, so a day with just a nap logged shows no sleep yet.
 */
export function selectDayMainSleep(sleep: readonly SleepLog[], date: string): SleepLog | null {
	return nights(sleep).find((s) => s.date.startsWith(date)) ?? null;
}
