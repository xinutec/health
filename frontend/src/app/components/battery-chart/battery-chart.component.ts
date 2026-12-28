import { ChangeDetectionStrategy, Component, ElementRef, Injector, type OnDestroy, afterNextRender, computed, effect, inject, input, signal, viewChild } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { ChartTheme, drawTimes, faded, TIMES_H } from "../../chart-theme";
import { type BatteryForecasts, type BatterySample, displayTzAt, type VelocityData } from "../../services/health.service";
import { browserTimezone, clockTicks, wallClockInZone } from "../../time-utils";
import { batteryMarker, batteryXRangeMulti, forecastLine } from "./battery-chart.logic";

/** Phone- and watch-battery level over the day, on one shared axis. The phone
 *  series comes from the `battery` field PhoneTrack records on each GPS fix; the
 *  watch series is one point per Fitbit device sync (`device_battery_log`).
 *  Canvas rendering mirrors the speed chart — same hi-DPI sizing and
 *  ResizeObserver redraw so a day switched on a hidden tab still paints when the
 *  tab is shown. */
@Component({
	selector: "app-battery-chart",
	standalone: true,
	imports: [MatCardModule],
	templateUrl: "./battery-chart.component.html",
	changeDetection: ChangeDetectionStrategy.OnPush,
	styleUrl: "./battery-chart.component.scss",
})
export class BatteryChartComponent implements OnDestroy {
	readonly data = input<VelocityData | null>(null);
	/** When each device runs out; given on today only. */
	readonly forecast = input<BatteryForecasts | null>(null);
	/** The lines under the legend, one per device with something to say. */
	readonly forecastLines = computed(() => {
		const f = this.forecast();
		if (f === null) return [];
		const now = Date.now() / 1000;
		const tz = browserTimezone();
		return [forecastLine("Phone", f.phone, now, tz), forecastLine("Watch", f.watch, now, tz)].filter((l) => l !== null);
	});
	readonly canvasRef = viewChild<ElementRef<HTMLCanvasElement>>("canvas");
	private readonly colours = inject(ChartTheme).colours;
	/** The phone's line (PhoneTrack) and the watch's (Fitbit). */
	readonly phoneColor = computed(() => this.colours().green);
	readonly watchColor = computed(() => this.colours().blue);

	/** Bumped by the ResizeObserver to re-run the draw effect when the
	 *  canvas resizes — including 0→visible after this tab is shown. */
	private readonly redrawTick = signal(0);
	private resizeObs: ResizeObserver | null = null;

	/** True once `data()` has resolved to a non-empty series (phone OR watch) —
	 *  drives the "no data" placeholder vs the canvas in the template. */
	hasData = signal(false);
	/** Whether the watch series has any points — drives the legend's watch row. */
	hasWatch = signal(false);

	/** For `afterNextRender` from inside the effect below. */
	private injector = inject(Injector);

	constructor() {
		effect(() => {
			this.redrawTick();
			const c = this.colours();
			const phoneColor = this.phoneColor();
			const watchColor = this.watchColor();
			const phone = this.data()?.battery ?? [];
			const watch = this.data()?.watchBattery ?? [];
			const segments = this.data()?.segments;
			this.hasData.set(phone.length > 0 || watch.length > 0);
			this.hasWatch.set(watch.length > 0);
			const canvasEl = this.canvasRef();
			if (canvasEl && !this.resizeObs) {
				this.resizeObs = new ResizeObserver(() => this.redrawTick.update((n) => n + 1));
				this.resizeObs.observe(canvasEl.nativeElement.parentElement ?? canvasEl.nativeElement);
			}
			if (!this.hasData() || !canvasEl) return;

			const canvas = canvasEl.nativeElement;
			const ctx = canvas.getContext("2d");
			if (!ctx) return;

			const range = batteryXRangeMulti([phone, watch]);
			if (!range) return;
			const { firstTs, lastTs, totalDuration } = range;

			// ⚠ Everything from here measures the canvas, and the two writes above
			// change the layout it sits in — the template hides a placeholder on
			// `hasData` and a legend row on `hasWatch`. A signal write schedules
			// change detection rather than performing it, so measuring in the
			// same pass sizes the canvas to the page as it was BEFORE those rows
			// appeared: on the first render, to a canvas that has not been laid
			// out at all. `afterNextRender` is the frame in which those numbers
			// exist.
			afterNextRender(
				() => {
					const dpr = window.devicePixelRatio || 1;
					const rect = canvas.getBoundingClientRect();
					canvas.width = rect.width * dpr;
					canvas.height = rect.height * dpr;
					ctx.scale(dpr, dpr);
					const w = rect.width;
					const h = rect.height;

					const padTop = 20;
					const padLeft = 40;
					// Headroom on the right so the end-of-day "NN%" label fits.
					const padRight = 34;
					const drawW = w - padLeft - padRight;
					const drawH = h - padTop - TIMES_H;

					const xPos = (ts: number): number => padLeft + ((ts - firstTs) / totalDuration) * drawW;
					// Battery is a percentage — the Y axis is always a fixed 0–100.
					const yPos = (level: number): number => padTop + drawH - (level / 100) * drawH;

					ctx.clearRect(0, 0, w, h);

					// Y-axis grid lines + labels at every 25%.
					ctx.strokeStyle = c.ink(0.08);
					ctx.fillStyle = c.ink(0.4);
					ctx.font = "11px sans-serif";
					ctx.textAlign = "right";
					for (let level = 0; level <= 100; level += 25) {
						const y = yPos(level);
						ctx.beginPath();
						ctx.moveTo(padLeft, y);
						ctx.lineTo(w - padRight, y);
						ctx.stroke();
						ctx.fillText(`${level}`, padLeft - 4, y + 4);
					}

					/** Draw one series: an optional fill under the line, the line, and a
					 *  dot + "NN%" label at its last reading. */
					const drawSeries = (series: readonly BatterySample[], color: string, fill: string | null): void => {
						if (series.length === 0) return;
						if (fill) {
							ctx.beginPath();
							for (let i = 0; i < series.length; i++) {
								const x = xPos(series[i].ts);
								const y = yPos(series[i].level);
								if (i === 0) ctx.moveTo(x, y);
								else ctx.lineTo(x, y);
							}
							ctx.lineTo(xPos(series[series.length - 1].ts), yPos(0));
							ctx.lineTo(xPos(series[0].ts), yPos(0));
							ctx.closePath();
							ctx.fillStyle = fill;
							ctx.fill();
						}

						ctx.strokeStyle = color;
						ctx.lineWidth = 1.75;
						ctx.lineJoin = "round";
						ctx.beginPath();
						for (let i = 0; i < series.length; i++) {
							const x = xPos(series[i].ts);
							const y = yPos(series[i].level);
							if (i === 0) ctx.moveTo(x, y);
							else ctx.lineTo(x, y);
						}
						ctx.stroke();

						const last = batteryMarker(series) ?? series[series.length - 1];
						const lx = xPos(last.ts);
						const ly = yPos(last.level);
						ctx.fillStyle = color;
						ctx.beginPath();
						ctx.arc(lx, ly, 3, 0, Math.PI * 2);
						ctx.fill();
						ctx.textAlign = "left";
						ctx.font = "12px sans-serif";
						ctx.fillText(`${last.level}%`, Math.min(lx + 6, w - padRight + 2), ly + 4);
					};

					// Phone keeps its filled area; the watch rides on top as a plain line
					// so the two are distinguishable where they overlap.
					drawSeries(phone, phoneColor, faded(phoneColor, 0.14));
					drawSeries(watch, watchColor, null);

					// On the clock of the timeline's own rows, so the two agree on a travel day.
					const ticks = clockTicks(firstTs * 1000, lastTs * 1000, drawW, (at) => wallClockInZone(at, displayTzAt(segments, at / 1000)));
					ctx.font = "11px sans-serif";
					ctx.fillStyle = c.ink(0.4);
					drawTimes(ctx, ticks, (at) => xPos(at / 1000), w, h);
				},
				{ injector: this.injector },
			);
		});
	}

	ngOnDestroy(): void {
		this.resizeObs?.disconnect();
	}
}
