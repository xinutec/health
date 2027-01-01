import { expect, test, type Page } from "@playwright/test";
// The fleet-shared harness, published as @xinutec/ui-harness (source repo
// ~/Code/ui-harness). Ships compiled JS, so it loads straight from node_modules.
import {
	expectBackGoesUp,
	expectBackClosesOverlay,
	expectCanvasLegible,
	expectCleanLayout,
	expectViewportIsPhone,
	expectIconFontLoaded,
	expectRecoversFromMissingBundle,
	expectUpInTheBar,
} from "@xinutec/ui-harness";
import { routesFrom, screens } from "@xinutec/ui-harness/routes";

import type {
	ActivityDay,
	EpisodeGeometry,
	BodyBefore,
	BodyDay,
	BreathingDay,
	DayRows,
	HeartRatePoint,
	HrvDay,
	RestHrDay,
	LatestFix,
	SleepLog,
	SleepStage,
	Spo2Day,
	UserInfo,
	VelocityData,
} from "../src/app/services/health.service";

/**
 * L2 phone-width layout harness for the health dashboard. Render the Day and
 * Trends tabs at a Pixel viewport with the backend mocked and BUSY data, and
 * assert no text collides and nothing overflows the width. The densest,
 * highest-risk rows here are the Trends `.trend-range` (a mat-button-toggle-
 * group beside a number field — the classic too-wide toggle row) and the Day
 * summary-cards grid. (settings.spec.ts covers /settings, the other historically
 * collision-prone screen.)
 */

// The dashboard keys its day view on todayLocal(), so the day the test runs is
// the day it fetches — date the first window element to today so the summary
// cards populate (matching life's relative-date fixtures).
const day = (offset: number): string => {
	const d = new Date();
	d.setDate(d.getDate() + offset);
	return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

const ME = {
	userId: "u_test_1",
	displayName: "Test User",
	nextcloudLinked: true,
	connections: { nextcloud: { status: "active" } },
	shareWindow: null,
} satisfies UserInfo;

const ACTIVITY = [
	{ date: day(0), steps: 8421, calories_total: 2310, calories_active: 640, distance_km: "6.2",
		minutes_sedentary: 620, minutes_lightly_active: 180, minutes_fairly_active: 25, minutes_very_active: 35, resting_heart_rate: 58 },
	{ date: day(-1), steps: 10233, calories_total: 2455, calories_active: 720, distance_km: "7.4",
		minutes_sedentary: 560, minutes_lightly_active: 210, minutes_fairly_active: 30, minutes_very_active: 45, resting_heart_rate: 57 },
] satisfies ActivityDay[];

const SLEEP = [
	{ log_id: "1234567890", date: day(0), start_time_utc: `${day(-1)}T22:10:00Z`, end_time_utc: `${day(0)}T06:05:00Z`, tz: "Europe/London",
		duration_ms: "28500000", efficiency: 94, minutes_asleep: 445, minutes_awake: 30, minutes_deep: 82,
		minutes_light: 250, minutes_rem: 113, minutes_wake: 30, is_main_sleep: 1 },
	{ log_id: "1234567891", date: day(-1), start_time_utc: `${day(-2)}T22:30:00Z`, end_time_utc: `${day(-1)}T06:00:00Z`, tz: "Europe/London",
		duration_ms: "27000000", efficiency: 91, minutes_asleep: 430, minutes_awake: 20, minutes_deep: 75,
		minutes_light: 240, minutes_rem: 115, minutes_wake: 20, is_main_sleep: 1 },
] satisfies SleepLog[];

const HRV = [
	{ date: day(0), daily_rmssd: 42.5, deep_rmssd: 48.1 },
	{ date: day(-1), daily_rmssd: 39.8, deep_rmssd: 45.0 },
] satisfies HrvDay[];

// A week with one unmeasured day: the chart must draw the gap, not a zero.
const REST_HR = [
	{ date: day(-6), median: 64, p25: 61, p75: 68, p05: 57, p95: 74, restMinutes: 410 },
	{ date: day(-5), median: 66, p25: 62, p75: 70, p05: 58, p95: 77, restMinutes: 355 },
	{ date: day(-4) },
	{ date: day(-3), median: 72.5, p25: 66, p75: 76, p05: 63, p95: 80, restMinutes: 360 },
	{ date: day(-2), median: 68, p25: 65, p75: 75, p05: 59, p95: 82, restMinutes: 505 },
	{ date: day(-1), median: 70, p25: 64, p75: 74, p05: 60, p95: 88, restMinutes: 415 },
	{ date: day(0), median: 74.5, p25: 69, p75: 83.5, p05: 68, p95: 88, restMinutes: 560 },
] satisfies RestHrDay[];

const BREATHING = [
	{ date: day(0), full_sleep_rate: "14.2", deep_sleep_rate: "13.4", light_sleep_rate: "14.6", rem_sleep_rate: "15.1" },
	{ date: day(-1), full_sleep_rate: "14.8", deep_sleep_rate: "0.0", light_sleep_rate: "16.1", rem_sleep_rate: "15.7" },
] satisfies BreathingDay[];

const SPO2 = [
	{ date: day(0), avg_value: "95.8", min_value: "92.1", max_value: "98.4" },
	{ date: day(-1), avg_value: "96.2", min_value: "93.0", max_value: "98.9" },
] satisfies Spo2Day[];

// Sparse, like real weigh-ins: the first day of the window has none, so the
// chart estimates it from BODY_BEFORE.
const BODY = [
	{ date: day(-23), weight_kg: "74.9", bmi: null, body_fat_pct: "18.9" },
	{ date: day(-16), weight_kg: "75.3", bmi: null, body_fat_pct: "19.2" },
	{ date: day(-6), weight_kg: "74.5", bmi: null, body_fat_pct: "18.7" },
	{ date: day(0), weight_kg: "74.2", bmi: null, body_fat_pct: "18.5" },
] satisfies BodyDay[];

const BODY_BEFORE = {
	since: day(-30),
	weight: { date: day(-36), value: 75.6 },
	bodyFat: { date: day(-36), value: 19.4 },
} satisfies BodyBefore;

// The instant and how far his clock was ahead of UTC then: the wire has no wall clock.
const STAGES = [
	{ ts_utc: `${day(-1)}T23:10:00Z`, utc_offset_min: "0", stage: "light", duration_seconds: 1800 },
	{ ts_utc: `${day(-1)}T23:40:00Z`, utc_offset_min: "0", stage: "deep", duration_seconds: 2400 },
	{ ts_utc: `${day(0)}T00:20:00Z`, utc_offset_min: "0", stage: "rem", duration_seconds: 1500 },
	{ ts_utc: `${day(0)}T00:45:00Z`, utc_offset_min: "0", stage: "wake", duration_seconds: 300 },
] satisfies SleepStage[];

// A sample a minute from six to six, the watch off from one to three: the axis has its
// hours to name and the line its break.
const INTRADAY = Array.from({ length: 720 }, (_, i): HeartRatePoint => {
	const at = new Date(Date.parse(`${day(0)}T06:00:00Z`) + i * 60_000);
	return { ts_utc: at.toISOString(), utc_offset_min: "0", bpm: 60 + (i % 7) };
}).filter((_, i) => i < 420 || i >= 540);

/** Mock every backend call the dashboard makes on load. Catch-all FIRST —
 *  Playwright runs handlers last-registered-first, so specifics below win. The
 *  more-specific sleep/stages route is registered AFTER the sleep window route
 *  so it takes priority for that URL. */
/** A day with real rows, so the timeline is actually RENDERED here.
 *
 * ⚠ This used to be `{points: [], segments: []}`, which drew an empty card and
 * made the layout assertions below pass by construction on the app's main view
 * (#1551). Overflow and collision are properties of real rows — a long
 * station-pair way name, a city header, a collapsed journey — so an empty list
 * cannot exercise them.
 *
 * The labels are deliberately among the longest the app produces: a
 * Circle-line station pair is the widest secondary line the timeline draws.
 */
// Midnight local on the day the app is showing, so the rows carry NO day-offset
// marker. Dating this to a fixed epoch put a "−1031d" badge on every row, which
// widens the time column and tests a layout the app never actually shows.
const DAY0 = (() => {
	const d = new Date();
	d.setHours(0, 0, 0, 0);
	return Math.floor(d.getTime() / 1000);
})();
const VELOCITY = {
	points: [],
	segments: [],
	states: [
		{ startTs: DAY0, endTs: DAY0 + 7 * 3600, mode: "sleeping", place: "Home",
		  city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600, endTs: DAY0 + 7 * 3600 + 1200, mode: "stationary",
		  place: "Home", city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600 + 1200, endTs: DAY0 + 7 * 3600 + 1560, mode: "walking",
		  wayName: "Wembley Park Boulevard", city: "Greater London", tz: "Europe/London" },
		// The wait for the train is part of the journey (`ServedJourneys.isStationWait`).
		{ startTs: DAY0 + 7 * 3600 + 1560, endTs: DAY0 + 7 * 3600 + 1800, mode: "stationary",
		  place: "Euston Square", city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600 + 1800, endTs: DAY0 + 7 * 3600 + 2700, mode: "train",
		  wayName: "Euston Square → King's Cross St Pancras · Circle Line",
		  city: "Greater London", tz: "Europe/London" },
		// A change of trains: a walk with a place, and no street.
		{ startTs: DAY0 + 7 * 3600 + 2700, endTs: DAY0 + 7 * 3600 + 2880, mode: "walking",
		  place: "King's Cross St Pancras", city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600 + 2880, endTs: DAY0 + 7 * 3600 + 3000, mode: "train",
		  wayName: "King's Cross St Pancras → Angel · Northern Line",
		  city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600 + 3000, endTs: DAY0 + 7 * 3600 + 3300, mode: "walking",
		  wayName: "Pancras Road", city: "Greater London", tz: "Europe/London" },
		{ startTs: DAY0 + 7 * 3600 + 3300, endTs: DAY0 + 12 * 3600, mode: "stationary",
		  place: "University College Hospital", city: "Greater London", tz: "Europe/London" },
	],
	journeys: [
		{
			startTs: DAY0 + 7 * 3600 + 1200,
			endTs: DAY0 + 7 * 3600 + 3300,
			legs: [
				{ startTs: DAY0 + 7 * 3600 + 1200, endTs: DAY0 + 7 * 3600 + 1560, mode: "walking" },
				{ startTs: DAY0 + 7 * 3600 + 1560, endTs: DAY0 + 7 * 3600 + 1800, mode: "stationary" },
				{ startTs: DAY0 + 7 * 3600 + 1800, endTs: DAY0 + 7 * 3600 + 2700, mode: "train",
				  line: "Circle Line", board: "Euston Square", alight: "King's Cross St Pancras" },
				{ startTs: DAY0 + 7 * 3600 + 2700, endTs: DAY0 + 7 * 3600 + 2880, mode: "walking" },
				{ startTs: DAY0 + 7 * 3600 + 2880, endTs: DAY0 + 7 * 3600 + 3000, mode: "train",
				  line: "Northern Line", board: "King's Cross St Pancras", alight: "Angel" },
				{ startTs: DAY0 + 7 * 3600 + 3000, endTs: DAY0 + 7 * 3600 + 3300, mode: "walking" },
			],
		},
	],
} satisfies VelocityData;

async function mockApi(page: Page): Promise<void> {
	await page.route("**/api/**", (r) => r.fulfill({ status: 204, body: "" }));
	await page.route("**/api/me", (r) => r.fulfill({ json: ME }));
	await page.route("**/api/activity*", (r) => r.fulfill({ json: ACTIVITY }));
	await page.route("**/api/day?*", (r) => {
		const date = new URL(r.request().url()).searchParams.get("date");
		const of = <T extends { date: string }>(rows: T[]): T[] => rows.filter((row) => row.date === date);
		return r.fulfill({ json: { activity: of(ACTIVITY), sleep: of(SLEEP) } satisfies DayRows });
	});
	await page.route("**/api/hrv*", (r) => r.fulfill({ json: HRV }));
	await page.route("**/api/body*", (r) => r.fulfill({ json: BODY }));
	await page.route("**/api/body/before*", (r) => r.fulfill({ json: BODY_BEFORE }));
	await page.route("**/api/breathing*", (r) => r.fulfill({ json: BREATHING }));
	await page.route("**/api/spo2*", (r) => r.fulfill({ json: SPO2 }));
	await page.route("**/api/sleep*", (r) => r.fulfill({ json: SLEEP }));
	await page.route("**/api/sleep/stages*", (r) => r.fulfill({ json: STAGES }));
	await page.route("**/api/heartrate/intraday*", (r) => r.fulfill({ json: INTRADAY }));
	await page.route("**/api/heartrate/rest*", (r) => r.fulfill({ json: REST_HR }));
	await page.route("**/api/velocity*", (r) => r.fulfill({ json: VELOCITY }));
	await page.route("**/api/location/latest", (r) => r.fulfill({ json: null satisfies LatestFix | null }));
}

/** Every screen in the route table (`routes.json`), not only those a test opens. */
for (const { route, url } of screens(
  routesFrom("e2e/routes.json"),
  { token: "sample-share-token" },
)) {
  test(`back from ${route} as the first screen goes up`, async ({ page }) => {
    await mockApi(page);
    await expectBackGoesUp(page, url);
  });
  test(`${route} lays out cleanly @ phone width`, async ({ page }, testInfo) => {
    await mockApi(page);
    await page.goto(url);
    await page.waitForLoadState("networkidle");
    await expectCleanLayout(page, testInfo);
  });
}

// The checker-checker: fail loudly here if the device preset is ever lost and
// the "phone width" suite silently runs at desktop width (defect 2).
test("the suite really runs at phone geometry", async ({ page }) => {
	await mockApi(page);
	await page.goto("/");
	await expectViewportIsPhone(page);
});

// Settings is drilled into from the dashboard: the scaffold's bar draws its arrow
// up, from the route's declaration, rather than the page drawing its own.
test("settings has its arrow up in the bar", async ({ page }) => {
	await mockApi(page);
	await page.goto("/");
	await page.getByText("Your Day").waitFor();
	await page.getByRole("link", { name: "Settings" }).click();
	await page.waitForURL("**/settings");
	await expectUpInTheBar(page);
});

// A service worker can serve an index naming a bundle a later deploy removed, and
// the app's own recovery is inside that bundle (#1820). The recovery is inline in
// `src/index.html`; this is the check that it is there and works.
test("a bundle a deploy removed reloads into the app, not a blank screen", async ({ page }) => {
	await mockApi(page);
	await expectRecoversFromMissingBundle(page, "/", "text=Your Day");
});

test("dashboard Day tab — summary cards + charts: lays out cleanly @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.goto("/");
	await page.getByText("Steps").first().waitFor();
	await page.getByText("Resting HR").waitFor();
	await page.getByText("Sleep Stages").waitFor(); // a chart card is present → tab content laid out
	// The toolbar's mat-icons (settings/logout) must render as glyphs, not their
	// ligature words.
	await expectIconFontLoaded(page);

	// ⚠ PROVE THE TIMELINE ACTUALLY DREW ROWS. The mock used to be empty, and
	// the assertions below then passed on a blank card — the defect #1551
	// records. If this waits time out, the layout checks are meaningless.
	await page.getByText("Your Day").waitFor();
	await page.getByText("University College Hospital").waitFor();
	// The fixture's day IS today, so the day-in-progress note is on screen and
	// its two wrapped lines are part of what the overlap check below reads
	// (#1271). Asserted rather than assumed — a note that silently stopped
	// rendering would leave the layout checks passing on a card without it.
	await page.getByText("Still being recorded").waitFor();

	await expectCleanLayout(page, testInfo);

	// EXPANDED is where the widest content is: a collapsed journey hides its
	// legs, and a leg carries the longest secondary the app draws (a Circle-line
	// station pair). Check the layout in that state too.
	await page.getByRole("button", { name: "Expand all" }).click();
	await page.getByText("Circle Line", { exact: false }).first().waitFor();
	await page.getByText("changing at King's Cross St Pancras").waitFor();
	await expectCleanLayout(page, testInfo);
});

// A walk's stretch that no mapped path and no sharp fix backs is inferred, and
// must look it: the same line, dashed, between solid neighbours.
test("Map tab — a walk's unbacked stretch draws dashed", async ({ page }, testInfo) => {
	await mockApi(page);
	// Metres north and east of a point in London, as the fold would ship them.
	const at = (north: number, east: number, ts: number, inferred = false) => ({
		lat: 51.5 + north / 111_320,
		lon: -0.12 + east / 69_300,
		ts: DAY0 + 8 * 3600 + ts,
		...(inferred ? { inferred } : {}),
	});
	const episodes = [
		{
			startTs: DAY0 + 8 * 3600,
			endTs: DAY0 + 8 * 3600 + 600,
			mode: "walking",
			kind: "matched",
			points: [at(0, 0, 0), at(0, 150, 120), at(120, 260, 300, true), at(120, 420, 480), at(260, 420, 600)],
		},
	] satisfies EpisodeGeometry[];
	await page.route("**/api/velocity*", (r) => r.fulfill({ json: { ...VELOCITY, episodes } satisfies VelocityData }));
	// No tiles: the line is what is under test, and the suite must not need the network.
	await page.route(/tile\.openstreetmap\.org/, (r) => r.abort());
	await page.goto("/");
	await page.getByRole("tab", { name: "Map" }).click();

	// Lines only: the position marker is a filled path beside them.
	const lines = page.locator('.leaflet-overlay-pane path[fill="none"]');
	await expect(lines).toHaveCount(3);
	await expect(lines.nth(0)).not.toHaveAttribute("stroke-dasharray");
	await expect(lines.nth(1)).toHaveAttribute("stroke-dasharray", "6 6");
	await expect(lines.nth(2)).not.toHaveAttribute("stroke-dasharray");
	await page.screenshot({ path: testInfo.outputPath("map-dashed-stretch.png") });

	// Tapping the dashed stretch says why it is dashed; a solid one does not.
	// The tab slides in; measure where it lands, not mid-slide.
	await expect(page.locator(".leaflet-container")).toBeInViewport({ ratio: 1 });
	const box = (await lines.nth(1).boundingBox())!;
	await page.touchscreen.tap(box.x + box.width / 2, box.y + box.height / 2);
	await expect(page.locator(".leaflet-popup-content")).toContainText("dashed: no mapped path");
	// The popup fades in and the map pans to hold it; picture it settled.
	await page.waitForFunction(() => {
		const popup = document.querySelector(".leaflet-popup");
		return popup !== null && getComputedStyle(popup).opacity === "1";
	});
	await expect(page.locator(".leaflet-popup")).toBeInViewport({ ratio: 1 });
	await page.screenshot({ path: testInfo.outputPath("map-dashed-popup.png") });
	await page.locator(".leaflet-popup-close-button").click();
	await expect(page.locator(".leaflet-popup")).toHaveCount(0);
	const solid = (await lines.nth(0).boundingBox())!;
	await page.touchscreen.tap(solid.x + 2, solid.y + solid.height / 2);
	await expect(page.locator(".leaflet-popup-content")).toContainText("map-matched");
	await expect(page.locator(".leaflet-popup-content")).not.toContainText("dashed:");
});

// The widest the notice gets: a day before today, on two lines.
test("Day tab — a silent phone is told of @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.route("**/api/velocity*", (r) =>
		r.fulfill({ json: { ...VELOCITY, phoneSilentSince: DAY0 - 41_700 } satisfies VelocityData }),
	);
	await page.goto("/");
	const note = page.getByText("No position from the phone since");
	await note.scrollIntoViewIfNeeded();
	await expectIconFontLoaded(page);
	await expectCleanLayout(page, testInfo);
	await page.locator("app-timeline").screenshot({ path: testInfo.outputPath("silent-phone.png") });
});

test("dashboard Trends tab — no text overlaps @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.goto("/");
	await page.getByRole("tab", { name: "Trends" }).click();
	// Trends-only titles (Steps/Sleep also appear on Day — disambiguate).
	await page.getByText("Resting Heart Rate").waitFor();
	await page.getByText("Heart Rate Variability (RMSSD)").waitFor();
	await page.getByText("Breathing Rate").waitFor();
	await page.getByText("Blood Oxygen (SpO2)").waitFor();
	await page.getByText("30d", { exact: true }).waitFor(); // the range toggle row (mat-button-toggle)
	await expectCleanLayout(page, testInfo);
});

/** A day with a track, which the speed and battery charts are drawn from. */
const TRACK = {
	...VELOCITY,
	points: [0, 4, 5, 0, 22, 61, 35, 0, 5, 18, 30, 0].map((speedKmh, i) => ({
		ts: DAY0 + 7 * 3600 + i * 600,
		lat: 51.5,
		lon: -0.12,
		speedKmh,
		bearing: 0,
	})),
	battery: Array.from({ length: 24 }, (_, i) => ({ ts: DAY0 + i * 3600, level: 100 - i * 3 })),
	watchBattery: Array.from({ length: 12 }, (_, i) => ({ ts: DAY0 + i * 7200, level: 90 - i * 4 })),
} satisfies VelocityData;

/** Open the day with every chart in place and drawn. Chart.js grows a line from its
 *  axis over a second of the page's clock, so the test moves that clock: a slow
 *  machine is then not measured in mid-growth. */
async function openCharts(page: Page, scheme: "light" | "dark"): Promise<void> {
	await page.clock.install();
	await page.emulateMedia({ colorScheme: scheme });
	await mockApi(page);
	await page.route("**/api/velocity*", (r) => r.fulfill({ json: TRACK }));
	await page.goto("/");
	await chartsDrawn(page, 4);
}

async function chartsDrawn(page: Page, count: number): Promise<void> {
	await expect(page.locator("canvas")).toHaveCount(count);
	await page.waitForLoadState("networkidle");
	await page.clock.runFor(2_000);
}

// A canvas takes nothing from the stylesheet: a colour picked for the dark page is
// near nothing on the light one, and only the pixels say so.
for (const scheme of ["light", "dark"] as const) {
	test(`every chart is legible on the ${scheme} page`, async ({ page }, testInfo) => {
		await openCharts(page, scheme);
		await expectCanvasLegible(page, testInfo);
		await page.getByRole("tab", { name: "Trends" }).click();
		await chartsDrawn(page, 8);
		await expectCanvasLegible(page, testInfo);
	});
}

// The day's charts are drawn behind the map too, where they have no size.
test("the page lives on when the day changes behind the Map tab", async ({ page }) => {
	await mockApi(page);
	await page.goto("/");
	await expect(page.locator("app-intraday-hr canvas")).toBeVisible();
	await page.getByRole("tab", { name: "Map" }).click();
	await expect(page.locator("app-intraday-hr")).toBeHidden();
	await page.getByRole("button", { name: "Previous day" }).click();
	await page.waitForLoadState("networkidle");
	await page.getByRole("tab", { name: "Day" }).click();
	await expect(page.locator("app-intraday-hr canvas")).toBeVisible();
});

test("Map tab — a day that could not be loaded is not called one without location", async ({ page }) => {
	await mockApi(page);
	let network = false;
	await page.route("**/api/velocity*", (r) => (network ? r.fulfill({ json: VELOCITY }) : r.abort()));
	await page.goto("/?tab=map");
	await expect(page.getByText("Couldn't load your location").filter({ visible: true })).toBeVisible();
	await expect(page.getByText("No location data for this day")).toHaveCount(0);
	network = true;
	await page.getByRole("button", { name: "Retry" }).filter({ visible: true }).click();
	await expect(page.locator("app-map")).toBeVisible();
});

test("Map tab — shows where he is when the day could not be loaded", async ({ page }) => {
	await mockApi(page);
	await page.route("**/api/velocity*", (r) => r.abort());
	await page.route(/tile\.openstreetmap\.org/, (r) => r.abort());
	await page.route("**/api/location/latest", (r) =>
		r.fulfill({ json: { lat: 51.5, lon: -0.1, ts: Date.now() / 1000, accuracy: 10 } satisfies LatestFix }),
	);
	await page.goto("/?tab=map");
	await expect(page.getByText("Couldn't load your location").filter({ visible: true })).toBeVisible();
	await expect(page.getByText("Last seen")).toBeVisible();
});

test("without a network the page says so, and asks nobody to sign in @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	let network = false;
	await page.route("**/api/me", (r) => (network ? r.fulfill({ json: ME }) : r.abort()));
	await page.goto("/");
	await expect(page.getByText("No connection to the server")).toBeVisible();
	await expect(page.getByText("Sign in")).toHaveCount(0);
	await expectCleanLayout(page, testInfo);
	await page.screenshot({ path: testInfo.outputPath("no-connection.png") });
	network = true;
	await page.getByRole("button", { name: "Try again" }).click();
	await expect(page.locator(".day-label:visible")).toHaveText("Today");
});

test("come back to without a network, the page keeps what it shows and says so @ phone width", async ({ page }, testInfo) => {
	await page.clock.install({ time: new Date(`${day(0)}T12:00:00`) });
	await mockApi(page);
	let network = true;
	await page.route("**/api/**", (r) => (network ? r.fallback() : r.abort()));
	await page.goto("/");
	await expect(page.getByText("8,421")).toBeVisible();
	network = false;
	await page.clock.fastForward("05:00");
	await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")));
	await expect(page.getByText("Couldn't refresh. This is from 12:00.")).toBeVisible();
	await expect(page.getByText("8,421")).toBeVisible();
	await expect(page.getByText("University College Hospital").first()).toBeVisible();
	await expectCleanLayout(page, testInfo);
	await page.screenshot({ path: testInfo.outputPath("came-back-offline.png") });
	network = true;
	await page.evaluate(() => window.dispatchEvent(new Event("online")));
	await expect(page.getByText("Couldn't refresh")).toHaveCount(0);
});

// The phone's app keeps the page over night: it must not call yesterday today then.
test("a page left open over night shows the new day in the morning", async ({ page }) => {
	const asked: (string | null)[] = [];
	await page.clock.install({ time: new Date(`${day(0)}T22:00:00`) });
	await mockApi(page);
	await page.route("**/api/velocity*", (r) => {
		asked.push(new URL(r.request().url()).searchParams.get("date"));
		return r.fulfill({ json: VELOCITY });
	});
	await page.goto("/");
	const heading = page.locator(".day-label:visible");
	await expect(heading).toHaveText("Today");
	await expect(page.getByText("8,421")).toBeVisible();
	await page.clock.fastForward("10:00:00");
	await expect.poll(() => asked.at(-1)).toBe(day(1));
	await expect(heading).toHaveText("Today");
	await expect(page.getByText("8,421"), "yesterday's steps are not today's").toBeHidden();
	await page.getByRole("button", { name: "Previous day" }).click();
	await expect(heading).toHaveText("Yesterday");
	await expect(page.getByText("8,421")).toBeVisible();
});

test("every chart is drawn again when the phone goes dark", async ({ page }) => {
	const pixels = () =>
		page.locator("canvas").evaluateAll((all: HTMLCanvasElement[]) => all.map((c) => c.toDataURL()));
	await openCharts(page, "light");
	const light = await pixels();
	await page.emulateMedia({ colorScheme: "dark" });
	// The page hears of it in its own time.
	await expect
		.poll(
			async () => {
				await page.clock.runFor(1_000);
				return (await pixels()).filter((p, i) => p === light[i]).length;
			},
			{ message: "charts still in the light page's colours" },
		)
		.toBe(0);
});

test("the overflow menu holds Log out @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.goto("/");
	const more = page.getByRole("button", { name: "More" });
	await more.click();
	await expect(page.getByRole("menuitem", { name: "Log out" })).toBeVisible();
	// The menu fades in; check and picture it opaque, not mid-fade.
	await page.waitForFunction(() => {
		const panel = document.querySelector(".mat-mdc-menu-panel");
		return panel !== null && getComputedStyle(panel).opacity === "1";
	});
	await page.screenshot({ path: testInfo.outputPath("overflow-menu.png") });
	await expectCleanLayout(page, testInfo, { root: ".mat-mdc-menu-panel" });
	await page.keyboard.press("Escape");
	await expect(page.getByRole("menuitem", { name: "Log out" })).toHaveCount(0);
});

test("rest heart rate: the ? opens its explanation as a bottom sheet @ phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.goto("/");
	await page.getByRole("tab", { name: "Trends" }).click();
	const help = page.getByRole("button", { name: "What this chart shows" });
	await help.scrollIntoViewIfNeeded();
	await page.screenshot({ path: testInfo.outputPath("rest-hr-card.png") });
	await help.click();
	// The sheet slides up; check and picture where it lands, not mid-slide. (Its
	// entry needs the animation: with animations off it never arrives.)
	await expect(page.getByRole("button", { name: "Close" })).toBeInViewport({ ratio: 1 });
	await page.screenshot({ path: testInfo.outputPath("rest-hr-help.png") });
	// The sheet covers the page by design; check the sheet itself.
	await expectCleanLayout(page, testInfo, { root: "app-rest-hr-help" });
	await page.getByRole("button", { name: "Close" }).click();
	await expect(page.getByText("Heart rate awake at rest", { exact: true })).toHaveCount(0);

	// The phone's back gesture closes the sheet, and only the sheet.
	await expectBackClosesOverlay(page, async () => {
		await help.click();
		await expect(page.getByRole("button", { name: "Close" })).toBeInViewport({ ratio: 1 });
	});
	await expect(help).toBeVisible();
});

test("Trends tab — the charts fit again once the phone is turned back", async ({ page }) => {
	const upright = page.viewportSize()!;
	const rightmost = () =>
		page.locator("canvas:visible").evaluateAll((all) => Math.max(...all.map((c) => c.getBoundingClientRect().right)));
	await mockApi(page);
	await page.goto("/?tab=trends");
	await expect(page.locator("canvas:visible")).toHaveCount(8);
	await page.setViewportSize({ width: upright.height, height: upright.width });
	await expect.poll(rightmost).toBeGreaterThan(upright.width);
	await page.setViewportSize(upright);
	await expect.poll(rightmost).toBeLessThanOrEqual(upright.width);
});

// A finger on the map moves the map: a screen it fills cannot be scrolled.
test("Map tab — leaves room around the map on a phone on its side", async ({ page }) => {
	const upright = page.viewportSize()!;
	await page.setViewportSize({ width: upright.height, height: upright.width });
	await mockApi(page);
	await page.route(/tile\.openstreetmap\.org/, (r) => r.abort());
	await page.goto("/?tab=map");
	const map = await page.locator(".leaflet-container").boundingBox();
	expect(map?.height).toBeLessThanOrEqual(upright.width * 0.75);
});

test("dashboard Trends tab — charts must not overflow the phone width", async ({ page }, testInfo) => {
	await mockApi(page);
	await page.goto("/");
	// Kill CSS transitions/animations: the Material tab-slide translates the whole
	// tab-body ~55px right mid-animation, so a measurement taken during the slide
	// reads every child's right edge as past the viewport (a transient that
	// self-corrects when the slide lands at translateX(0)). We want the SETTLED
	// layout, so disable animations and let the tab switch instantly.
	await page.addStyleTag({
		content: "*,*::before,*::after{transition:none!important;animation:none!important}",
	});
	await page.getByRole("tab", { name: "Trends" }).click();
	await page.getByText("Resting Heart Rate").waitFor();
	// Also wait for chart.js's ResizeObserver to settle the canvas width.
	await page.locator("app-steps-chart canvas").waitFor();
	await page.waitForFunction(
		() => {
			// The previous width is parked on the canvas rather than on `window`:
			// `dataset` is typed, so the poll needs no assertion to say what it is
			// storing, and the value lives on the element it describes.
			const c = document.querySelector<HTMLCanvasElement>(
				"app-steps-chart canvas",
			);
			if (!c) return false;
			const w = String(Math.round(c.getBoundingClientRect().width));
			const prev = c.dataset["settledWidth"];
			c.dataset["settledWidth"] = w;
			return w !== "0" && prev === w;
		},
		null,
		{ polling: 120, timeout: 10_000 },
	);
	await expectCleanLayout(page, testInfo);
});
