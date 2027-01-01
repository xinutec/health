import { type ComponentFixture, TestBed } from "@angular/core/testing";
import { signal } from "@angular/core";
import { provideRouter, Router } from "@angular/router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
	type ActivityDay,
	type Auth,
	type DayRows,
	HealthService,
	type HeartRatePoint,
	type SleepLog,
	type VelocityData,
} from "../../services/health.service";
import { todayLocal } from "../../time-utils";
import { DashboardComponent } from "./dashboard.component";

function activity(date: string, steps = 5000): ActivityDay {
	return {
		date,
		steps,
		calories_total: 2000,
		calories_active: 500,
		distance_km: "4",
		minutes_sedentary: 600,
		minutes_lightly_active: 100,
		minutes_fairly_active: 20,
		minutes_very_active: 30,
		resting_heart_rate: 60,
	};
}

function mainSleep(date: string, minutes = 489): SleepLog {
	return {
		log_id: "1",
		date,
		start_time_utc: `${date}T21:00:00Z`,
		end_time_utc: `${date}T05:00:00Z`,
		tz: "Europe/London",
		duration_ms: String(minutes * 60_000),
		efficiency: 90,
		minutes_asleep: minutes,
		minutes_awake: 10,
		minutes_deep: 90,
		minutes_light: 250,
		minutes_rem: 100,
		minutes_wake: 30,
		is_main_sleep: 1,
	};
}

/** A promise whose resolution the test triggers by hand — lets a test
 *  interleave the overlapping day-loads a fast burst of navigation
 *  produces, deterministically. */
interface Deferred<T> {
	promise: Promise<T>;
	resolve: (value: T) => void;
	reject: (reason?: unknown) => void;
}
function deferred<T>(): Deferred<T> {
	let resolve: (value: T) => void = () => {};
	let reject: (reason?: unknown) => void = () => {};
	const promise = new Promise<T>((res, rej) => {
		resolve = res;
		reject = rej;
	});
	return { promise, resolve, reject };
}

interface HealthMock {
	health: HealthService;
	/** Per-date deferred velocity loads, so the test controls completion order. */
	pending: Map<string, Deferred<VelocityData>>;
	/** Every `days` value the window resource asked `getActivity` for, in
	 *  order — lets a test assert the Trends control refetches at the new
	 *  span. */
	activityDaysSeen: number[];
}

/** A complete enough HealthService stand-in to run ngOnInit cleanly: a
 *  signed-in, Fitbit-linked owner. `getVelocity` is deferred per date so
 *  a test can resolve day-loads in any order; everything else resolves
 *  immediately. */
function makeHealthMock(
	opts: {
		activity?: ActivityDay[];
		sleep?: SleepLog[];
		heartRate?: HeartRatePoint[];
		/** What `/api/day` holds, when it differs from the Trends window (a day
		 *  older than the window). */
		dayRows?: DayRows;
		shareWindow?: { from: string; to: string; location: boolean };
	} = {},
): HealthMock {
	const pending = new Map<string, Deferred<VelocityData>>();
	const activityDaysSeen: number[] = [];
	const health = {
		user: signal({ shareWindow: opts.shareWindow ?? null }),
		shareToken: signal(null),
		// The real service is async; these stubs only have to satisfy that
		// signature, so they return a settled promise rather than pretending to
		// await something.
		checkAuth: () => Promise.resolve<Auth>("in"),
		clientLog: () => Promise.resolve(),
		syncPhoneTrackFilter: () => Promise.resolve(),
		getLatestFix: () => Promise.resolve(null),
		getBatteryForecast: () => Promise.resolve(null),
		getActivity: (days: number) => {
			activityDaysSeen.push(days);
			return Promise.resolve([...(opts.activity ?? [])]);
		},
		getSleep: () => Promise.resolve([...(opts.sleep ?? [])]),
		getHrv: () => Promise.resolve([]),
		getRestHr: () => Promise.resolve([]),
		getBody: () => Promise.resolve([]),
		getBodyBefore: () => Promise.resolve(null),
		getBreathing: () => Promise.resolve([]),
		getSpo2: () => Promise.resolve([]),
		// By date, as `/api/day` answers: every row stored for that day, whatever
		// the Trends window holds.
		getDay: (date: string) =>
			Promise.resolve({
				activity: (opts.dayRows?.activity ?? opts.activity ?? []).filter((a) => a.date.startsWith(date)),
				sleep: (opts.dayRows?.sleep ?? opts.sleep ?? []).filter((s) => s.date.startsWith(date)),
			}),
		getSleepStages: () => Promise.resolve([]),
		getHeartRateIntraday: () => Promise.resolve([...(opts.heartRate ?? [])]),
		getVelocity: (date: string) => {
			const d = deferred<VelocityData>();
			pending.set(date, d);
			return d.promise;
		},
	} as unknown as HealthService;
	return { health, pending, activityDaysSeen };
}

const vel = (): VelocityData => ({ points: [], segments: [] });

function setup(mock: HealthMock): ComponentFixture<DashboardComponent> {
	TestBed.configureTestingModule({
		imports: [DashboardComponent],
		providers: [provideRouter([{ path: "**", children: [] }]), { provide: HealthService, useValue: mock.health }],
	});
	return TestBed.createComponent(DashboardComponent);
}

/** Pump change detection + the microtask queue so ngOnInit's auth flow
 *  settles and the resource scheduler runs its loaders. */
async function pump(fixture: ComponentFixture<unknown>): Promise<void> {
	fixture.detectChanges();
	await new Promise((r) => setTimeout(r));
	fixture.detectChanges();
}

/** Run ngOnInit to completion: auth resolves, the user is ready, and the
 *  window + first day resources have started. Leaves the default-day
 *  (today) velocity load pending. */
async function boot(fixture: ComponentFixture<unknown>): Promise<void> {
	await pump(fixture);
	await pump(fixture);
}

describe("DashboardComponent — selected-day summary cards", () => {
	beforeEach(() => TestBed.resetTestingModule());

	it("shows the selected day's activity and sleep, not yesterday's", async () => {
		const today = "2026-05-10";
		const mock = makeHealthMock({
			activity: [activity("2026-05-09"), activity(today, 8000)],
			sleep: [mainSleep("2026-05-09"), mainSleep(today, 480)],
		});
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.selectedDate.set(today);
		await pump(fixture);

		expect(cmp.latestActivity()?.steps).toBe(8000);
		expect(cmp.latestSleep()?.minutes_asleep).toBe(480);
	});

	it("does NOT show yesterday's sleep when today has none synced yet", async () => {
		const today = "2026-05-10";
		const mock = makeHealthMock({
			activity: [activity("2026-05-09"), activity(today, 8000)],
			sleep: [mainSleep("2026-05-09")], // only yesterday's sleep synced
		});
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.selectedDate.set(today);
		await pump(fixture);

		expect(cmp.latestSleep()).toBeNull();
		expect(cmp.latestActivity()?.date).toBe(today);
	});

	it("shows the day's own row where the Trends window holds an older one", async () => {
		const today = todayLocal();
		const mock = makeHealthMock({
			activity: [activity(today, 200)],
			dayRows: { activity: [activity(today, 8000)], sleep: [] },
		});
		const fixture = setup(mock);
		await boot(fixture);
		expect(fixture.componentInstance.latestActivity()?.steps).toBe(8000);
	});

	it("shows a day older than the Trends window from its own fetch", async () => {
		const old = "2026-02-03";
		const mock = makeHealthMock({
			// The window holds the last N days only; the day itself is stored.
			activity: [activity("2026-05-09")],
			sleep: [mainSleep("2026-05-09")],
			dayRows: { activity: [activity(old, 6100)], sleep: [mainSleep(old, 410)] },
		});
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.selectedDate.set(old);
		await pump(fixture);

		expect(cmp.latestActivity()?.steps).toBe(6100);
		expect(cmp.latestSleep()?.minutes_asleep).toBe(410);
	});
});

describe("DashboardComponent — concurrent day navigation", () => {
	beforeEach(() => TestBed.resetTestingModule());

	it("steps one day per changeDay call in a fast synchronous burst", () => {
		const cmp = setup(makeHealthMock()).componentInstance;
		cmp.selectedDate.set("2026-05-14");
		cmp.changeDay(-1);
		cmp.changeDay(-1);
		cmp.changeDay(-1);
		cmp.changeDay(-1);
		expect(cmp.selectedDate()).toBe("2026-05-10");
	});

	it("shows only the landed-on day's velocity when an earlier day's load resolves last", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.selectedDate.set("2026-05-14");
		await pump(fixture); // load starts for 2026-05-14
		cmp.selectedDate.set("2026-05-10");
		await pump(fixture); // load starts for 2026-05-10; the -14 load is superseded

		const velLanded = vel();
		// Out of order: the landed-on day returns first, the abandoned
		// older day's request returns last.
		mock.pending.get("2026-05-10")?.resolve(velLanded);
		mock.pending.get("2026-05-14")?.resolve(vel());
		await pump(fixture);

		expect(cmp.velocity()).toBe(velLanded);
	});

	it("a stale day's late result never overwrites the current day", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.selectedDate.set("2026-05-14");
		await pump(fixture);
		cmp.selectedDate.set("2026-05-10");
		await pump(fixture);

		// The day the user left resolves after they moved on; 2026-05-10
		// never resolves.
		mock.pending.get("2026-05-14")?.resolve(vel());
		await pump(fixture);

		// The stale 2026-05-14 payload was discarded; the current day's
		// default (null) still stands.
		expect(cmp.velocity()).toBeNull();
	});
});

describe("DashboardComponent — loading UX (rendered DOM)", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const q = (fixture: ComponentFixture<unknown>, sel: string): Element | null =>
		(fixture.nativeElement as HTMLElement).querySelector(sel);

	it("first paint shows the full-screen boot spinner, not the tabs", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		await boot(fixture); // auth resolved, first day's velocity still pending
		expect(q(fixture, ".app-loading"), "boot spinner present").toBeTruthy();
		expect(q(fixture, ".view-tabs"), "tabs hidden until first day loads").toBeFalsy();
	});

	it("after the first day loads, the tabs render and nothing is stale", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		expect(q(fixture, ".app-loading"), "boot spinner gone").toBeFalsy();
		expect(q(fixture, ".view-tabs"), "tabs visible").toBeTruthy();
		expect(q(fixture, ".day-body.stale"), "not stale once loaded").toBeFalsy();
	});

	it("day-navigation dims the body with an overlay — never a full-screen reset", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		cmp.changeDay(-1); // navigate; the new day's velocity is now pending
		await pump(fixture);

		// The regression guard for the redesign: a reload keeps the tabs and
		// the (dimmed) previous content with an in-body overlay — it must NOT
		// fall back to the full-screen boot spinner or blank the page.
		expect(q(fixture, ".app-loading"), "no full-screen reset on day-nav").toBeFalsy();
		expect(q(fixture, ".view-tabs"), "tabs stay mounted").toBeTruthy();
		expect(q(fixture, ".day-body.stale"), "body dimmed during reload").toBeTruthy();
		expect(q(fixture, ".day-body-overlay"), "overlay spinner shown").toBeTruthy();

		// The landed-on day resolves → un-stale, overlay gone.
		mock.pending.get(cmp.selectedDate())?.resolve(vel());
		await pump(fixture);
		expect(q(fixture, ".day-body.stale"), "un-stale after load").toBeFalsy();
		expect(q(fixture, ".day-body-overlay"), "overlay gone after load").toBeFalsy();
	});

	it("the dimmed day keeps its own rows' days until the new one lands", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		const noonOf = (date: string): VelocityData => {
			const startTs = new Date(`${date}T12:00:00`).getTime() / 1000;
			return { ...vel(), states: [{ startTs, endTs: startTs + 600, mode: "stationary", place: date }] };
		};
		const timeline = () => q(fixture, "app-timeline")?.textContent ?? "";
		const today = todayLocal();
		await boot(fixture);
		mock.pending.get(today)?.resolve(noonOf(today));
		await pump(fixture);

		cmp.changeDay(-2);
		await pump(fixture);
		expect(q(fixture, ".day-body.stale"), "the day before is still loading").toBeTruthy();
		expect(timeline(), "today's row").toContain(today);
		expect(q(fixture, "app-timeline .day-offset"), "a row of its own day").toBeFalsy();

		mock.pending.get(cmp.selectedDate())?.resolve(noonOf(cmp.selectedDate()));
		await pump(fixture);
		expect(timeline(), "the row of the day asked for").toContain(cmp.selectedDate());
		expect(q(fixture, "app-timeline .day-offset"), "a row of its own day").toBeFalsy();
	});
});

describe("DashboardComponent — who is reading", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const page = (fixture: ComponentFixture<unknown>): HTMLElement => fixture.nativeElement as HTMLElement;
	const SIGN_IN = "Sign in to view your health data";

	it("says nothing of a sign-in until the server has answered", async () => {
		const mock = makeHealthMock();
		const answer = deferred<Auth>();
		Object.assign(mock.health, { checkAuth: () => answer.promise });
		const fixture = setup(mock);
		await boot(fixture);
		expect(page(fixture).textContent).not.toContain(SIGN_IN);
		expect(page(fixture).querySelector(".app-loading")).toBeTruthy();
		answer.resolve("out");
		await pump(fixture);
		expect(page(fixture).textContent).toContain(SIGN_IN);
	});

	it("without a network says that, not that he is signed out, and goes on once there is one", async () => {
		const mock = makeHealthMock();
		let reachable = false;
		Object.assign(mock.health, { checkAuth: () => Promise.resolve<Auth>(reachable ? "in" : "unreachable") });
		const fixture = setup(mock);
		await boot(fixture);
		expect(page(fixture).textContent).not.toContain(SIGN_IN);
		expect(page(fixture).textContent).toContain("No connection to the server");

		page(fixture).querySelector<HTMLButtonElement>(".prompt button")?.click();
		await pump(fixture);
		expect(page(fixture).textContent, "tried again in vain").toContain("No connection to the server");

		reachable = true;
		window.dispatchEvent(new Event("online"));
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);
		expect(page(fixture).querySelector(".view-tabs")).toBeTruthy();
	});
});

describe("DashboardComponent — Trends window control", () => {
	beforeEach(() => TestBed.resetTestingModule());

	it("defaults to a 30-day window and fetches that span once", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		expect(cmp.trendDays()).toBe(30);
		expect(mock.activityDaysSeen).toEqual([30]);
	});

	it("setTrendDays refetches the window at the new span", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.setTrendDays(90);
		await pump(fixture);

		expect(cmp.trendDays()).toBe(90);
		expect(mock.activityDaysSeen).toEqual([30, 90]);
	});

	it("clamps out-of-range and fractional inputs to [1, 365] integers", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.setTrendDays(0);
		expect(cmp.trendDays()).toBe(1);
		cmp.setTrendDays(10_000);
		expect(cmp.trendDays()).toBe(365);
		cmp.setTrendDays(45.7);
		expect(cmp.trendDays()).toBe(46);
	});

	it("ignores a no-op set so it does not refetch or push history", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		cmp.setTrendDays(30); // already the default
		await pump(fixture);

		expect(mock.activityDaysSeen).toEqual([30]);
	});

	it("restores the window from a ?trendDays= query param on first paint", async () => {
		const mock = makeHealthMock();
		TestBed.configureTestingModule({
			imports: [DashboardComponent],
			providers: [
				provideRouter([{ path: "**", children: [] }]),
				{ provide: HealthService, useValue: mock.health },
			],
		});
		const router = TestBed.inject(Router);
		await router.navigate([], { queryParams: { trendDays: "90" } });
		const fixture = TestBed.createComponent(DashboardComponent);
		await boot(fixture);

		expect(fixture.componentInstance.trendDays()).toBe(90);
		expect(mock.activityDaysSeen).toEqual([90]);
	});
});

describe("DashboardComponent — velocity load failure", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const q = (fixture: ComponentFixture<unknown>, sel: string): Element | null =>
		(fixture.nativeElement as HTMLElement).querySelector(sel);

	it("shows a retry affordance, not the empty state, when velocity fails to load", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);

		// The velocity request rejects (server/network error — not an abort).
		mock.pending.get(todayLocal())?.reject(new Error("backend error"));
		await pump(fixture);

		expect(cmp.velocityError(), "error state set on failure").toBe(true);
		expect(q(fixture, ".velocity-error"), "retry banner rendered").toBeTruthy();
		// The empty-state charts must not render in the error branch.
		expect(q(fixture, "app-timeline"), "timeline chart hidden under error").toBeFalsy();
	});

	it("clears the error and re-renders the day after a successful retry", async () => {
		const mock = makeHealthMock();
		const fixture = setup(mock);
		const cmp = fixture.componentInstance;
		await boot(fixture);
		mock.pending.get(todayLocal())?.reject(new Error("backend error"));
		await pump(fixture);
		expect(cmp.velocityError()).toBe(true);

		// Retry kicks off a fresh load; resolving it clears the error and
		// brings the charts back.
		cmp.retryDay();
		await pump(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		expect(cmp.velocityError(), "error cleared after successful retry").toBe(false);
		expect(q(fixture, ".velocity-error"), "retry banner gone").toBeFalsy();
		expect(q(fixture, "app-timeline"), "timeline chart restored").toBeTruthy();
	});
});

describe("DashboardComponent — a page left open", () => {
	const at = (day: number, hour: number, minute = 0): Date => new Date(2026, 5, day, hour, minute);
	const bpm = (n: number): HeartRatePoint => ({ ts_utc: "2026-06-16T08:00:00", bpm: n, utc_offset_min: "0" });

	beforeEach(() => {
		TestBed.resetTestingModule();
		vi.useFakeTimers({ toFake: ["Date"], now: at(16, 9) });
		vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
	});
	afterEach(() => {
		TestBed.resetTestingModule();
		vi.useRealTimers();
		vi.restoreAllMocks();
	});

	/** The page with today on it, and the reader away until `back`. */
	async function opened(mock: HealthMock): Promise<ComponentFixture<DashboardComponent>> {
		const fixture = setup(mock);
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);
		return fixture;
	}
	async function comesBack(fixture: ComponentFixture<unknown>, back: Date): Promise<void> {
		vi.setSystemTime(back);
		document.dispatchEvent(new Event("visibilitychange"));
		await pump(fixture);
	}
	const label = (fixture: ComponentFixture<unknown>): string =>
		(fixture.nativeElement as HTMLElement).querySelector(".day-label")?.textContent?.trim() ?? "";

	it("reads the whole of today again when it is come back to, without the loading state", async () => {
		const rows = { activity: [activity("2026-06-16", 200)], sleep: [], heartRate: [bpm(50)] };
		const mock = makeHealthMock(rows);
		const fixture = await opened(mock);
		const cmp = fixture.componentInstance;
		expect(cmp.latestActivity()?.steps).toBe(200);

		rows.activity = [activity("2026-06-16", 8000)];
		rows.heartRate = [bpm(50), bpm(60)];
		await comesBack(fixture, at(16, 18));
		expect(cmp.dayLoading(), "nothing dims").toBe(false);
		const newer = vel();
		mock.pending.get("2026-06-16")?.resolve(newer);
		await pump(fixture);
		expect(cmp.latestActivity()?.steps, "the steps of now").toBe(8000);
		expect(cmp.intradayHr(), "the heart rate up to now").toHaveLength(2);
		expect(cmp.velocity(), "the timeline of now").toBe(newer);
	});

	it("reads the cards again when it is pulled down", async () => {
		const rows = { activity: [activity("2026-06-16", 200)], sleep: [] };
		const mock = makeHealthMock(rows);
		const fixture = await opened(mock);
		rows.activity = [activity("2026-06-16", 8000)];
		fixture.componentInstance.reloadAll();
		await pump(fixture);
		expect(fixture.componentInstance.latestActivity()?.steps).toBe(8000);
	});

	it("keeps what it shows, and says so, when it is come back to without a network", async () => {
		const mock = makeHealthMock({ activity: [activity("2026-06-16", 200)], heartRate: [bpm(50)] });
		const fixture = await opened(mock);
		const cmp = fixture.componentInstance;
		const shown = cmp.velocity();
		const offline = (): Promise<never> => Promise.reject(new TypeError("Failed to fetch"));
		Object.assign(mock.health, {
			getActivity: offline,
			getSleep: offline,
			getDay: offline,
			getHeartRateIntraday: offline,
			getVelocity: offline,
		});
		await comesBack(fixture, at(16, 18));
		expect(cmp.latestActivity()?.steps).toBe(200);
		expect(cmp.activity(), "the Trends chart").toHaveLength(1);
		expect(cmp.intradayHr()).toHaveLength(1);
		expect(cmp.velocity()).toBe(shown);
		const notice = (): string | undefined =>
			(fixture.nativeElement as HTMLElement).querySelector(".load-error p")?.textContent?.trim();
		expect(notice()).toBe("Couldn't refresh. This is from 09:00.");

		cmp.reloadAll();
		await pump(fixture);
		expect(cmp.velocity(), "pulled down in vain").toBe(shown);
		expect(notice()).toBe("Couldn't refresh. This is from 09:00.");

		cmp.changeDay(-1);
		await pump(fixture);
		expect(notice(), "a day never read").toMatch(/^Couldn't load .*heart rate.*activity.*sleep/);
		expect(cmp.velocityError()).toBe(true);
		cmp.changeDay(1);
		await pump(fixture);

		const online = makeHealthMock({ activity: [activity("2026-06-16", 8000)] });
		Object.assign(mock.health, online.health);
		vi.setSystemTime(at(16, 19));
		window.dispatchEvent(new Event("online"));
		await pump(fixture);
		await pump(fixture);
		online.pending.get("2026-06-16")?.resolve(vel());
		await pump(fixture);
		expect(cmp.latestActivity()?.steps, "the network is back").toBe(8000);
		expect(notice()).toBeUndefined();
	});

	it("shows the last known position until the first new one", async () => {
		const fix = { lat: 51.5, lon: -0.1, ts: at(16, 8, 59).getTime() / 1000, accuracy: 10 };
		localStorage.setItem("health:live-fix", JSON.stringify(fix));
		try {
			const fixture = await opened(makeHealthMock());
			expect(fixture.componentInstance.liveFix()).toEqual(fix);
			fixture.componentInstance.changeDay(-1);
			await pump(fixture);
			expect(fixture.componentInstance.liveFix(), "today is still on screen").toEqual(fix);
		} finally {
			localStorage.clear();
		}
	});

	it("shows the new day the next morning, not yesterday as today", async () => {
		const rows = { activity: [activity("2026-06-16", 200)], sleep: [] };
		const mock = makeHealthMock(rows);
		const fixture = await opened(mock);
		rows.activity = [activity("2026-06-17", 31), activity("2026-06-16", 9000)];
		await comesBack(fixture, at(17, 8));
		const cmp = fixture.componentInstance;
		expect(cmp.selectedDate()).toBe("2026-06-17");
		mock.pending.get("2026-06-17")?.resolve(vel());
		await pump(fixture);
		expect(label(fixture)).toBe("Today");
		expect(cmp.latestActivity()?.steps).toBe(31);
		cmp.changeDay(-1);
		await pump(fixture);
		expect(label(fixture), "the day left open").toBe("Yesterday");
		expect(cmp.canGoRight()).toBe(true);
	});

	it("goes on to the new day at midnight while it is being read", async () => {
		vi.useFakeTimers({ toFake: ["Date", "setTimeout", "clearTimeout"], now: at(16, 23, 59), shouldAdvanceTime: true });
		const fixture = await opened(makeHealthMock());
		expect(fixture.componentInstance.selectedDate()).toBe("2026-06-16");
		vi.advanceTimersByTime(66_000);
		await pump(fixture);
		expect(fixture.componentInstance.selectedDate()).toBe("2026-06-17");
		vi.advanceTimersByTime(24 * 3_600_000);
		await pump(fixture);
		expect(fixture.componentInstance.selectedDate(), "and at the one after").toBe("2026-06-18");
	});

	it("keeps a day that was chosen, and calls it what it is by then", async () => {
		const mock = makeHealthMock();
		const fixture = await opened(mock);
		const cmp = fixture.componentInstance;
		cmp.changeDay(-1);
		await pump(fixture);
		mock.pending.get("2026-06-15")?.resolve(vel());
		await pump(fixture);
		expect(label(fixture)).toBe("Yesterday");
		await comesBack(fixture, at(17, 8));
		expect(cmp.selectedDate()).toBe("2026-06-15");
		expect(label(fixture)).toBe("Mon, Jun 15");
	});
});

describe("DashboardComponent — a day still being decoded", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const q = (fixture: ComponentFixture<unknown>, sel: string): Element | null =>
		(fixture.nativeElement as HTMLElement).querySelector(sel);

	it("fetches a day whose newer decode is on its way again, without the loading state", async () => {
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"], shouldAdvanceTime: true });
		try {
			const mock = makeHealthMock();
			const fixture = setup(mock);
			const cmp = fixture.componentInstance;
			await boot(fixture);
			const first = { ...vel(), refreshing: true };
			mock.pending.get(todayLocal())?.resolve(first);
			await pump(fixture);
			expect(cmp.velocity(), "the stored day is shown meanwhile").toBe(first);
			const asked = mock.pending.get(todayLocal());

			// After the retry interval the day is asked for again, in the
			// background: nothing dims while it is on its way.
			vi.advanceTimersByTime(30_000);
			await pump(fixture);
			const again = mock.pending.get(todayLocal());
			expect(again, "asked again").not.toBe(asked);
			expect(cmp.dayLoading(), "no loading state for a background fetch").toBe(false);
			const newer = vel();
			again?.resolve(newer);
			await pump(fixture);
			expect(cmp.velocity(), "the newer day replaces the shown one").toBe(newer);

			// It has landed: nothing asks again.
			vi.advanceTimersByTime(120_000);
			await pump(fixture);
			expect(mock.pending.get(todayLocal()), "no further fetch").toBe(again);
		} finally {
			vi.useRealTimers();
		}
	});

	it("says the day is being decoded in place of the timeline, and asks again", async () => {
		// Fake time that also runs with real time, so the fixture helpers
		// still settle while the retry interval can be jumped.
		vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"], shouldAdvanceTime: true });
		try {
			const mock = makeHealthMock();
			const fixture = setup(mock);
			const cmp = fixture.componentInstance;
			await boot(fixture);
			mock.pending.get(todayLocal())?.resolve({ ...vel(), decoding: true });
			await pump(fixture);

			expect(cmp.dayDecoding(), "decoding state set").toBe(true);
			expect(q(fixture, ".velocity-decoding"), "decoding note rendered").toBeTruthy();
			expect(q(fixture, "app-timeline"), "no timeline while decoding").toBeFalsy();

			// After the retry interval the day is asked for again; its decode
			// has landed and the timeline replaces the note.
			vi.advanceTimersByTime(30_000);
			await pump(fixture);
			mock.pending.get(todayLocal())?.resolve(vel());
			await pump(fixture);
			expect(q(fixture, ".velocity-decoding"), "note gone once decoded").toBeFalsy();
			expect(q(fixture, "app-timeline"), "timeline shown once decoded").toBeTruthy();
		} finally {
			vi.useRealTimers();
		}
	});
});

describe("DashboardComponent — a table that fails to load", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const text = (fixture: ComponentFixture<unknown>): string =>
		(fixture.nativeElement as HTMLElement).textContent ?? "";

	it("names the tables that failed instead of drawing them empty", async () => {
		// A failed fetch fell back to [] and drew as "no data" — the same
		// sentence a genuinely empty week gets (DL-TS-ERROR-IGNORED).
		const mock = makeHealthMock();
		mock.health.getSleep = () => Promise.reject(new Error("backend error"));
		mock.health.getHrv = () => Promise.reject(new Error("backend error"));
		const fixture = setup(mock);
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		expect(text(fixture)).toContain("Couldn't load sleep and HRV");
	});

	it("says so for the day's own tables too", async () => {
		const mock = makeHealthMock();
		mock.health.getSleepStages = () => Promise.reject(new Error("backend error"));
		const fixture = setup(mock);
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		expect(text(fixture)).toContain("Couldn't load sleep stages");
	});
});

describe("DashboardComponent — a share link with location off", () => {
	beforeEach(() => TestBed.resetTestingModule());

	const tabLabels = (fixture: ComponentFixture<unknown>): string[] =>
		Array.from((fixture.nativeElement as HTMLElement).querySelectorAll(".mdc-tab__text-label")).map(
			(e) => e.textContent?.trim() ?? "",
		);
	const window = (location: boolean) => ({ from: "2026-01-01", to: "2099-12-31", location });

	it("shows no Map tab and never asks for the day's timeline", async () => {
		const mock = makeHealthMock({ shareWindow: window(false) });
		const fixture = setup(mock);
		await boot(fixture);
		await pump(fixture);

		expect(mock.pending.size, "no velocity request").toBe(0);
		expect(tabLabels(fixture)).toEqual(["Day", "Trends"]);
	});

	it("the same link with location on keeps the Map tab", async () => {
		const mock = makeHealthMock({ shareWindow: window(true) });
		const fixture = setup(mock);
		await boot(fixture);
		mock.pending.get(todayLocal())?.resolve(vel());
		await pump(fixture);

		expect(tabLabels(fixture)).toEqual(["Day", "Trends", "Map"]);
	});
});
