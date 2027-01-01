import { describe, expect, it } from "vitest";
import {
	clockAt,
	type Clocked,
	clockTicks,
	formatDateInTz,
	seenAt,
	untilMidnight,
	wallClockAt,
	wallClockInZone,
} from "./time-utils";

const HOUR = 3_600_000;

describe("wallClockAt", () => {
	// 23:10 UTC on a summer night: the clock he saw read 00:10 at home, 01:10 in
	// Amsterdam.
	it("reads an instant by the offset its row brings", () => {
		const at = Date.parse("2026-06-15T23:10:00Z");
		expect(wallClockAt(at, 60)).toBe("00:10");
		expect(wallClockAt(at, 120)).toBe("01:10");
		expect(wallClockAt(at, 0)).toBe("23:10");
		expect(wallClockAt(at, -300)).toBe("18:10");
		expect(wallClockAt(at, 330)).toBe("04:40");
	});
});

describe("wallClockInZone", () => {
	it("follows the zone over the change to summer time", () => {
		expect(wallClockInZone(Date.parse("2026-06-15T23:10:00Z"), "Europe/London")).toBe("00:10");
		expect(wallClockInZone(Date.parse("2026-01-15T23:10:00Z"), "Europe/London")).toBe("23:10");
	});
});

describe("clockAt", () => {
	const row = (ts_utc: string, offset: number): Clocked => ({ ts_utc, utc_offset_min: String(offset) });

	// Woke at 02:00 in Berlin; an hour on, in London, the clock says 02:00 again.
	it("reads an instant on the clock of the row before it", () => {
		const night = [row("2026-06-01T00:00:00Z", 120), row("2026-06-01T00:30:00Z", 120), row("2026-06-01T01:00:00Z", 60)];
		expect(clockAt(night, Date.parse("2026-06-01T00:00:00Z"))).toBe("02:00");
		expect(clockAt(night, Date.parse("2026-06-01T00:59:00Z"))).toBe("02:59");
		expect(clockAt(night, Date.parse("2026-06-01T01:00:00Z"))).toBe("02:00");
		expect(clockAt([], 0)).toBe("");
	});
});

describe("seenAt", () => {
	it("says the day he was last seen when it is not today", () => {
		const ts = Date.parse("2026-02-10T09:30:00Z") / 1000;
		expect(seenAt(ts, "Europe/London", "2026-02-10")).toBe("09:30");
		expect(seenAt(ts, "Europe/London", "2026-02-11")).toBe("10 Feb, 09:30");
	});
});

describe("clockTicks", () => {
	const t0 = Date.parse("2026-02-10T06:00:00Z");
	const read = (hours: number, widthPx: number, offsetMin: number) =>
		clockTicks(t0, t0 + hours * HOUR, widthPx, (at) => wallClockAt(at, offsetMin));

	it("names the full hours of the clock he saw, where they lie", () => {
		const day = read(13, 280, 60);
		expect(day.map((t) => t.label)).toEqual(["08:00", "10:00", "12:00", "14:00", "16:00", "18:00", "20:00"]);
		expect(day[0].at).toBe(t0 + HOUR);
	});

	it("keeps a phone's width from crowding, and says something of the first minutes", () => {
		expect(read(24, 300, 0).map((t) => t.label)).toEqual(["08:00", "12:00", "16:00", "20:00", "00:00", "04:00"]);
		expect(read(0.5, 300, 0).map((t) => t.label)).toEqual(["06:00", "06:15", "06:30"]);
	});

	it("follows him into another zone, leaving out the time that would touch the one before", () => {
		// At 10:00 UTC his clock goes from 11:00 to 12:00.
		const clock = (at: number) => wallClockAt(at, at < t0 + 4 * HOUR ? 60 : 120);
		const day = clockTicks(t0, t0 + 13 * HOUR, 280, clock);
		expect(day.map((t) => t.label)).toEqual(["08:00", "10:00", "14:00", "16:00", "18:00", "20:00"]);
		expect(day[2].at).toBe(t0 + 6 * HOUR);
	});

	it("writes a time once where the clock goes back over it", () => {
		// At 13:00 UTC, his 15:00, the clock goes back to 14:00.
		const clock = (at: number) => wallClockAt(at, at < t0 + 7 * HOUR ? 120 : 60);
		const day = clockTicks(t0, t0 + 13 * HOUR, 280, clock);
		expect(day.map((t) => t.label)).toEqual(["08:00", "10:00", "12:00", "14:00", "16:00", "18:00", "20:00"]);
	});

	it("names the midnight a day's first sample comes seconds after", () => {
		const midnight = Date.parse("2026-02-11T00:00:00Z");
		const day = clockTicks(midnight + 4_000, midnight + 24 * HOUR - 2_000, 300, (at) => wallClockAt(at, 0));
		expect(day[0]).toEqual({ at: midnight + 4_000, label: "00:00" });
	});

	// Without the rule the count never ends, and the page with it.
	it("names nothing on a hidden chart, which has no width", () => {
		expect(read(24, 0, 0)).toEqual([]);
		expect(read(24, -48, 0)).toEqual([]);
	});

	it("strikes the hours of a zone half an hour off", () => {
		expect(read(3, 300, 330).map((t) => t.label)).toEqual(["11:30", "12:00", "12:30", "13:00", "13:30", "14:00", "14:30"]);
	});
});

describe("untilMidnight", () => {
	it("is what is left of the day", () => {
		expect(untilMidnight(new Date(2026, 5, 16, 23, 59))).toBe(60_000);
	});

	// A day has 23 or 25 hours where the clocks change.
	it("ends every day of the year at its own midnight", () => {
		for (let d = 1; d <= 365; d++) {
			const now = new Date(2026, 0, d, 0, 30);
			const end = now.getTime() + untilMidnight(now);
			expect(formatDateInTz(new Date(end - 1))).toBe(formatDateInTz(now));
			expect(formatDateInTz(new Date(end))).toBe(formatDateInTz(new Date(2026, 0, d + 1, 12)));
		}
	});
});
