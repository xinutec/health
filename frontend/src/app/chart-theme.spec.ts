import { afterEach, describe, expect, it, vi } from "vitest";
import { formatDay } from "./chart-theme";

describe("formatDay", () => {
	afterEach(() => vi.unstubAllEnvs());

	it("names the row's own day, west of Greenwich too", () => {
		vi.stubEnv("TZ", "America/Toronto");
		expect(new Date("2026-08-22T00:00:00Z").getDate()).toBe(21);
		expect(formatDay("2026-08-22T00:00:00.000Z")).toBe("Aug 22");
		expect(formatDay("2026-08-22")).toBe("Aug 22");
	});
});
