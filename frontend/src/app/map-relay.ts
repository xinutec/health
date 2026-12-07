import { DOCUMENT, Injectable, inject, signal } from "@angular/core";

/**
 * The owner's open app fills the map mirror: it leases one queued map question
 * from the server, asks Overpass itself, and posts the gzipped answer back
 * (`backend::osm_relay`). Overpass refuses the server's address and still
 * answers a phone or a laptop.
 *
 * One question at a time per device, only while the page is visible, and only
 * on Wi-Fi or a wired link: an answer is megabytes. A failure backs off, as
 * Overpass asks when it is at capacity.
 */

/** What `navigator.connection` reports, where the browser has it. */
export interface NetInfo {
	type?: string;
	saveData?: boolean;
}

/** A question to ask Overpass (`osm_relay::Lease`). */
export interface RelayLease {
	id: number;
	query: string;
	urls: string[];
	expiresInS: number;
}

/** What is left of the map queue (`osm_relay::Progress`). */
export interface RelayProgress {
	due: number;
	resting: number;
}

/** What this device's relay is doing, for the line under the map. */
export type RelayState =
	| { kind: "off" }
	| { kind: "fetching" }
	| { kind: "notWifi" }
	| { kind: "idle" }
	| { kind: "retrying"; at: number };

/** The line under the map: what is left, what this device did, what it does now. */
export function relayLine(
	progress: RelayProgress | null,
	fetched: number,
	state: RelayState,
	clock: (ms: number) => string,
): string | null {
	if (progress === null || state.kind === "off") return null;
	const left = progress.due + progress.resting;
	const parts = [`Map data: ${left.toLocaleString("en-GB")} area${left === 1 ? "" : "s"} left`, `${fetched} fetched here`];
	switch (state.kind) {
		case "fetching":
			parts.push("fetching");
			break;
		case "notWifi":
			parts.push("paused off Wi-Fi");
			break;
		case "idle":
			parts.push(left === 0 ? "done" : "nothing due yet");
			break;
		case "retrying":
			parts.push(`Overpass busy, next try ${clock(state.at)}`);
			break;
	}
	return parts.join(" · ");
}

/** The wait after the first failure, ms; each later one doubles, to the cap. */
export const BACKOFF_BASE_MS = 60_000;
export const BACKOFF_CAP_MS = 30 * 60_000;
/** The pause between answered questions, ms. */
export const BETWEEN_MS = 5_000;
/** The wait when nothing is due, ms. */
export const IDLE_MS = 10 * 60_000;
/** How long Overpass is given for one answer, ms. */
export const FETCH_TIMEOUT_MS = 120_000;

/**
 * Whether this device may fetch now. The Android app's answer (`unmetered`,
 * null in a browser) decides where there is one: behind a VPN the page's own
 * link type is "unknown" whatever carries it. Otherwise a link that says what it
 * is must be Wi-Fi or wired, and one that does not (a desktop browser, or
 * "unknown") counts only on a device with a fine pointer, as a phone that hides
 * its link is on mobile data as often as not.
 */
export function mayRelay(
	net: NetInfo | undefined,
	visible: boolean,
	online: boolean,
	finePointer: boolean,
	unmetered: boolean | null = null,
): boolean {
	if (!visible || !online) return false;
	if (net?.saveData === true) return false;
	if (unmetered !== null) return unmetered;
	if (net?.type === "wifi" || net?.type === "ethernet") return true;
	if (net?.type !== undefined && net.type !== "unknown") return false;
	return finePointer;
}

/** The Android app's `NetworkBridge` (an origin-bound web message listener). */
interface NetworkBridge {
	postMessage(message: string): void;
	onmessage: ((ev: { data: string }) => void) | null;
}

function isBridge(x: unknown): x is NetworkBridge {
	return typeof x === "object" && x !== null && "postMessage" in x && typeof x.postMessage === "function";
}

/** Ask the Android app whether the connection is unmetered; null in a browser,
 *  or when it does not answer within a second. */
export function askUnmetered(win: Window | null): Promise<boolean | null> {
	const found: unknown = win === null ? undefined : Reflect.get(win, "NetworkBridge");
	if (!isBridge(found)) return Promise.resolve(null);
	const bridge = found;
	return new Promise((resolve) => {
		const timer = setTimeout(() => resolve(null), 1000);
		bridge.onmessage = (ev) => {
			clearTimeout(timer);
			resolve(ev.data === "true" ? true : ev.data === "false" ? false : null);
		};
		bridge.postMessage(JSON.stringify({ op: "unmetered" }));
	});
}

/** The wait after `failures` failures in a row: none at none. */
export function backoffMs(failures: number): number {
	if (failures <= 0) return 0;
	return Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** (failures - 1));
}

@Injectable({ providedIn: "root" })
export class MapRelay {
	private readonly doc = inject(DOCUMENT);
	private running = false;
	private failures = 0;
	/** What is left of the queue, refreshed each round; null until first read. */
	readonly progress = signal<RelayProgress | null>(null);
	/** Answers this page has handed back since it opened. */
	readonly fetched = signal(0);
	readonly state = signal<RelayState>({ kind: "off" });

	/** Start the loop; idempotent. Call only for the owner's own session. */
	start(): void {
		if (this.running) return;
		this.running = true;
		void this.loop();
	}

	private async eligible(): Promise<boolean> {
		const nav = navigator as Navigator & { connection?: NetInfo };
		const view = this.doc.defaultView;
		const fine = typeof view?.matchMedia === "function" && view.matchMedia("(pointer: fine)").matches;
		const unmetered = await askUnmetered(view);
		return mayRelay(nav.connection, this.doc.visibilityState === "visible", navigator.onLine, fine, unmetered);
	}

	private sleep(ms: number): Promise<void> {
		return new Promise((resolve) => setTimeout(resolve, ms));
	}

	private async readProgress(): Promise<void> {
		const res = await fetch("/api/map-relay/progress");
		// eslint-disable-next-line @typescript-eslint/no-unsafe-type-assertion -- the server's `Progress`, declared above
		if (res.ok) this.progress.set((await res.json()) as RelayProgress);
	}

	private async loop(): Promise<void> {
		for (;;) {
			let wait: number;
			try {
				await this.readProgress();
				if (!(await this.eligible())) {
					this.state.set({ kind: "notWifi" });
					await this.sleep(60_000);
					continue;
				}
				this.state.set({ kind: "fetching" });
				wait = await this.once();
			} catch {
				// A request to our own server failed: the next look is later.
				this.failures += 1;
				wait = backoffMs(this.failures);
			}
			if (wait === IDLE_MS) this.state.set({ kind: "idle" });
			else if (wait > BETWEEN_MS) this.state.set({ kind: "retrying", at: Date.now() + wait });
			await this.sleep(wait);
		}
	}

	/** One question: lease, ask, answer. Returns how long to wait before the next. */
	private async once(): Promise<number> {
		const res = await fetch("/api/map-relay/lease", { method: "POST" });
		if (res.status === 204) return IDLE_MS;
		if (!res.ok) throw new Error(`lease: HTTP ${res.status}`);
		// eslint-disable-next-line @typescript-eslint/no-unsafe-type-assertion -- the server's `Lease`, declared above
		const lease = (await res.json()) as RelayLease;
		const url = lease.urls[0];
		let why: string | null = null;
		let packed: ArrayBuffer | null = null;
		try {
			const answer = await fetch(url, {
				method: "POST",
				// A form body is a simple request: no preflight, which Overpass refuses.
				body: new URLSearchParams({ data: lease.query }),
				signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
			});
			if (!answer.ok || answer.body === null) {
				why = `HTTP ${answer.status}`;
			} else {
				// Streamed into the compressor: an answer can be tens of megabytes.
				packed = await new Response(answer.body.pipeThrough(new CompressionStream("gzip"))).arrayBuffer();
			}
		} catch (e) {
			why = e instanceof Error ? `${e.name}: ${e.message}` : "fetch failed";
		}
		if (packed !== null) {
			const sent = await fetch(`/api/map-relay/${lease.id}/answer`, {
				method: "POST",
				headers: { "Content-Type": "application/gzip" },
				body: packed,
			});
			if (!sent.ok && sent.status !== 410) throw new Error(`answer: HTTP ${sent.status}`);
			if (sent.ok) this.fetched.update((n) => n + 1);
			this.failures = 0;
			return BETWEEN_MS;
		}
		await fetch(`/api/map-relay/${lease.id}/failed`, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ why }),
		});
		this.failures += 1;
		return backoffMs(this.failures);
	}
}
