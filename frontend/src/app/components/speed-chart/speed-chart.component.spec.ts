import { TestBed } from "@angular/core/testing";
import { describe, expect, it } from "vitest";
import type { TrackSegment } from "../../services/health.service";
import { SpeedChartComponent } from "./speed-chart.component";

const leg = (mode: string, more: Partial<TrackSegment> = {}): TrackSegment => ({ startTs: 0, endTs: 600, mode, ...more });

describe("SpeedChartComponent", () => {
	it("names the modes its bands are painted in, not those they were first read as", () => {
		const fixture = TestBed.createComponent(SpeedChartComponent);
		const segments = [leg("walking"), leg("driving", { vehicleKind: "bus" }), leg("driving", { refinedMode: "vehicle" }), leg("walking")];
		fixture.componentRef.setInput("data", { points: [], segments });
		expect(fixture.componentInstance.uniqueModes()).toEqual(["walking", "bus", "vehicle"]);
	});
});
