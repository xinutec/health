import { describe, expect, it } from "vitest";
import { BACKOFF_BASE_MS, BACKOFF_CAP_MS, backoffMs, mayRelay } from "./map-relay";

// An answer is megabytes: the relay runs on Wi-Fi or a wire, never on what may
// be mobile data, and never in a page nobody is looking at.
describe("when a device fetches map data", () => {
	it("fetches on Wi-Fi and on a wire", () => {
		expect(mayRelay({ type: "wifi" }, true, true, false)).toBe(true);
		expect(mayRelay({ type: "ethernet" }, true, true, false)).toBe(true);
	});

	it("does not fetch on mobile data or with data saver on", () => {
		expect(mayRelay({ type: "cellular" }, true, true, true)).toBe(false);
		expect(mayRelay({ type: "wifi", saveData: true }, true, true, true)).toBe(false);
	});

	it("does not fetch hidden or offline", () => {
		expect(mayRelay({ type: "wifi" }, false, true, true)).toBe(false);
		expect(mayRelay({ type: "wifi" }, true, false, true)).toBe(false);
	});

	// A desktop browser reports no link type; a phone that hides it may be on
	// mobile data, so only a fine pointer stands in for "a desktop".
	it("without a link type, fetches on a desktop and not on a touch device", () => {
		expect(mayRelay(undefined, true, true, true)).toBe(true);
		expect(mayRelay({}, true, true, false)).toBe(false);
	});
});

describe("backing off after failures", () => {
	it("waits nothing before the first failure, then doubles to the cap", () => {
		expect(backoffMs(0)).toBe(0);
		expect(backoffMs(1)).toBe(BACKOFF_BASE_MS);
		expect(backoffMs(2)).toBe(2 * BACKOFF_BASE_MS);
		expect(backoffMs(50)).toBe(BACKOFF_CAP_MS);
	});
});
