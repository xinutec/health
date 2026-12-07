import { describe, expect, it } from "vitest";
import { BACKOFF_BASE_MS, BACKOFF_CAP_MS, askUnmetered, backoffMs, mayRelay, relayLine } from "./map-relay";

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

describe("the line under the map", () => {
	const clock = () => "15:42";
	it("says nothing until the queue is read, or where the page does not fetch", () => {
		expect(relayLine(null, 0, { kind: "fetching" }, clock)).toBeNull();
		expect(relayLine({ due: 3, resting: 1 }, 0, { kind: "off" }, clock)).toBeNull();
	});
	it("counts every area left, due or resting, and what this page fetched", () => {
		expect(relayLine({ due: 2400, resting: 31 }, 3, { kind: "fetching" }, clock)).toBe(
			"Map data: 2,431 areas left · 3 fetched here · fetching",
		);
	});
	it("says when it waits, and why", () => {
		expect(relayLine({ due: 1, resting: 0 }, 0, { kind: "retrying", at: 0 }, clock)).toBe(
			"Map data: 1 area left · 0 fetched here · Overpass busy, next try 15:42",
		);
		expect(relayLine({ due: 5, resting: 0 }, 0, { kind: "notWifi" }, clock)).toContain("paused off Wi-Fi");
		expect(relayLine({ due: 0, resting: 0 }, 9, { kind: "idle" }, clock)).toContain("done");
	});
});

// Behind a VPN the page's own link type is "unknown" on Wi-Fi and on mobile
// data alike; the Android app knows which (`NetworkBridge`).
describe("the Android app's answer", () => {
	it("decides where there is one", () => {
		expect(mayRelay({ type: "unknown" }, true, true, false, true)).toBe(true);
		expect(mayRelay({ type: "wifi" }, true, true, true, false)).toBe(false);
	});
	it("does not override a hidden page or data saver", () => {
		expect(mayRelay({ type: "unknown" }, false, true, false, true)).toBe(false);
		expect(mayRelay({ type: "unknown", saveData: true }, true, true, false, true)).toBe(false);
	});
	it("without it, an unknown link counts only with a fine pointer", () => {
		expect(mayRelay({ type: "unknown" }, true, true, false)).toBe(false);
		expect(mayRelay({ type: "unknown" }, true, true, true)).toBe(true);
	});
	it("is null in a browser", async () => {
		expect(await askUnmetered(null)).toBeNull();
	});
});
