import { TestBed } from "@angular/core/testing";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HealthService } from "./health.service";

const ME = {
	userId: "u",
	displayName: "Test User",
	nextcloudLinked: true,
	connections: { nextcloud: { status: "active" } },
	shareWindow: null,
};

describe("HealthService.checkAuth", () => {
	beforeEach(() => TestBed.resetTestingModule());
	afterEach(() => vi.unstubAllGlobals());

	const asks = (answer: () => Promise<Response>) => {
		vi.stubGlobal("fetch", answer);
		return TestBed.inject(HealthService).checkAuth();
	};
	const says = (status: number, body: unknown = {}) => () =>
		Promise.resolve(new Response(JSON.stringify(body), { status }));

	it("knows who is signed in, and that nobody is", async () => {
		expect(await asks(says(200, ME))).toBe("in");
		expect(TestBed.inject(HealthService).user()?.userId).toBe("u");
		expect(await asks(says(401))).toBe("out");
		expect(TestBed.inject(HealthService).user()).toBeNull();
	});

	// 504 is what the service worker answers for a network that is not there.
	it("does not take a missing answer for a signed-out one", async () => {
		expect(await asks(() => Promise.reject(new TypeError("Failed to fetch")))).toBe("unreachable");
		for (const status of [500, 502, 504]) expect(await asks(says(status)), String(status)).toBe("unreachable");
	});
});
