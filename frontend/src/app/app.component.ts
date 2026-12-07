import { Component, computed, effect, inject, signal, ChangeDetectionStrategy } from "@angular/core";
import { toSignal } from "@angular/core/rxjs-interop";
import { NavigationEnd, Router, RouterLink, RouterOutlet } from "@angular/router";
import { filter, map, startWith } from "rxjs/operators";
import { SwUpdates } from "./sw-updates";
import { MatButtonModule } from "@angular/material/button";
import { MatIconModule } from "@angular/material/icon";
import { MatMenuModule } from "@angular/material/menu";
import { MatSnackBar, MatSnackBarModule } from "@angular/material/snack-bar";
import { MatTooltipModule } from "@angular/material/tooltip";
import { Scaffold } from "@xinutec/ui-scaffold";
import { ReauthBannerComponent } from "./components/reauth-banner/reauth-banner.component";
import { HealthService } from "./services/health.service";
import { installErrorReporting } from "./client-diagnostics";
import { Telemetry } from "./telemetry";
import { MapRelay } from "./map-relay";

/** What kind of view the current URL maps to. Drives toolbar
 *  controls visibility (the share button, gear and overflow menu disappear
 *  in share mode; the reauth banner hides too — the recipient has
 *  no path to fix the owner's connection). */
type AppMode = "dashboard" | "settings" | "share";

@Component({
	selector: "app-root",
	standalone: true,
	imports: [
		Scaffold,
		MatButtonModule,
		MatIconModule,
		MatMenuModule,
		MatSnackBarModule,
		MatTooltipModule,
		RouterLink,
		RouterOutlet,
		ReauthBannerComponent,
	],
	templateUrl: "./app.component.html",
	changeDetection: ChangeDetectionStrategy.OnPush,
	styleUrl: "./app.component.scss",
})
export class AppComponent {
	readonly health = inject(HealthService);
	private readonly router = inject(Router);
	// Instrumented from the shell alone: a trace each screen had to remember to
	// join would have holes in exactly the screens nobody thought about.
	private readonly telemetry = inject(Telemetry);
	private readonly mapRelay = inject(MapRelay);
	private readonly swUpdates = inject(SwUpdates);

	/** Mirror of `router.url` as a signal, recomputed on every
	 *  NavigationEnd. `startWith(router.url)` seeds the value so
	 *  the toolbar renders correctly on first paint. */
	private readonly url = toSignal(
		this.router.events.pipe(
			filter((e): e is NavigationEnd => e instanceof NavigationEnd),
			map((e) => e.urlAfterRedirects),
			startWith(this.router.url),
		),
		{ initialValue: this.router.url },
	);

	readonly mode = computed<AppMode>(() => {
		const u = this.url();
		if (u.startsWith("/share/")) return "share";
		if (u === "/settings" || u.startsWith("/settings?") || u.startsWith("/settings/")) return "settings";
		return "dashboard";
	});

	private readonly snackBar = inject(MatSnackBar);

	/** The share link for the toolbar quick-copy button, or null while
	 *  no share link is active.
	 *
	 *  A share link is, by definition, "the view I'm looking at, handed to
	 *  someone else." The dashboard already round-trips its whole view
	 *  state through the URL query string and restores from it on load, so
	 *  the URL *is* the canonical view — and the share link is just that
	 *  URL with the path swapped to the share token: the current query
	 *  string carried verbatim onto `s.url`. No allowlist to maintain, so
	 *  any view param the dashboard adds (date, tab, trendDays, …) rides
	 *  along automatically and none can silently drop out of sync. */
	readonly shareUrl = computed<string | null>(() => {
		const s = this.health.shareStatus();
		if (!s?.active || !s.url) return null;
		const u = this.url();
		const qIdx = u.indexOf("?");
		return qIdx < 0 ? s.url : s.url + u.slice(qIdx);
	});

	/** Short commit SHA of the RUNNING BACKEND image (from /version), shown
	 *  in the footer so a stale deploy/client is visible at a glance — the same
	 *  bottom-note pattern as the recall web app. null until loaded; "dev" on a
	 *  local non-docker run. */
	readonly version = signal<string | null>(null);

	constructor() {
		// Install browser error/unhandledrejection listeners up-front so
		// any failure during auth or initial render still gets reported.
		installErrorReporting(this.health);

		// What the person *did*, beside the errors above. Different question,
		// same stdout.
		this.telemetry.init();

		// Wired once here, so no view has to know a service worker exists.
		this.swUpdates.start();

		// One unauthenticated fetch.
		fetch("/version")
			.then((r) => (r.ok ? r.json() : null))
			.then((v: { sha?: string } | null) => {
				if (v?.sha) this.version.set(v.sha.slice(0, 7));
			})
			// dev-lint: allow-ignored-error a failure just leaves the version footer empty
			.catch(() => {});

		// The owner's open app fills the map mirror, which Overpass will not
		// answer the server for. Never in share mode: a recipient fetches nothing
		// into the owner's mirror.
		effect(() => {
			if (this.health.user() && this.mode() !== "share" && this.health.shareToken() === null) {
				this.mapRelay.start();
			}
		});

		// Load the owner's share status once the user is known, so the
		// toolbar can offer a quick-copy button. Skipped in share mode:
		// /api/share is owner-only and a recipient has no link to copy.
		effect(() => {
			if (this.health.user() && this.mode() !== "share" && this.health.shareStatus() === null) {
				// dev-lint: allow-ignored-error non-fatal: the Settings page remains the reliable path
				this.health.refreshShareStatus().catch(() => {});
			}
		});
	}

	/** Copy a share link to the clipboard with a transient
	 *  confirmation. The link carries the day and tab currently open
	 *  (see `shareUrl`) so the recipient lands on the same view. */
	async copyShareLink(url: string): Promise<void> {
		try {
			await navigator.clipboard.writeText(url);
			this.snackBar.open("Share link copied", "Dismiss", { duration: 2000 });
		} catch {
			this.snackBar.open("Could not copy — open Settings to copy the link.", "Dismiss", { duration: 4000 });
		}
	}
}
