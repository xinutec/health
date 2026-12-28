import { describe, expect, it } from "vitest";
import { steadySpeeds } from "./speed-chart.logic";

const at = (...speeds: number[]) => speeds.map((speedKmh, i) => ({ ts: i, lat: 0, lon: 0, bearing: 0, speedKmh }));

describe("steadySpeeds", () => {
	it("drops a lone leap of the position", () => {
		expect(steadySpeeds(at(2, 101, 24, 170, 68, 70))).toEqual([2, 24, 101, 68, 70, 70]);
	});

	it("keeps a ride's own speed", () => {
		expect(steadySpeeds(at(48, 86, 90, 96, 96, 97, 46))).toEqual([48, 86, 90, 96, 96, 96, 46]);
		expect(steadySpeeds(at(5))).toEqual([5]);
		expect(steadySpeeds([])).toEqual([]);
	});
});
