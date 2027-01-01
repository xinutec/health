import { Component, computed, effect, ElementRef, inject, input, type OnDestroy, signal, viewChild, ChangeDetectionStrategy } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { ChartTheme, drawTimes, TIMES_H } from "../../chart-theme";
import { modeStyle } from "../../modes";
import { displayTzAt, effectiveMode, type VelocityData } from "../../services/health.service";
import { clockTicks, wallClockInZone } from "../../time-utils";
import { steadySpeeds } from "./speed-chart.logic";

@Component({
	selector: "app-speed-chart",
	standalone: true,
	imports: [MatCardModule],
	templateUrl: './speed-chart.component.html',
	changeDetection: ChangeDetectionStrategy.OnPush,
	styleUrl: './speed-chart.component.scss',
})
export class SpeedChartComponent implements OnDestroy {
	private readonly colours = inject(ChartTheme).colours;
	readonly data = input<VelocityData | null>(null);
	readonly canvasRef = viewChild<ElementRef<HTMLCanvasElement>>("canvas");
	/** The modes the bands are painted in. */
	readonly uniqueModes = computed(() => [...new Set((this.data()?.segments ?? []).map(effectiveMode))]);
	/** Bumped by the ResizeObserver to re-run the draw effect when the
	 *  canvas resizes — including 0→visible after this tab is shown,
	 *  which is when a day switched on another tab left it blank. */
	private readonly redrawTick = signal(0);
	private resizeObs: ResizeObserver | null = null;

	constructor() {
		effect(() => {
			this.redrawTick();
			const c = this.colours();
			const vel = this.data();
			const canvasEl = this.canvasRef();
			if (canvasEl && !this.resizeObs) {
				this.resizeObs = new ResizeObserver(() => this.redrawTick.update((n) => n + 1));
				this.resizeObs.observe(canvasEl.nativeElement.parentElement ?? canvasEl.nativeElement);
			}
			if (!vel || vel.points.length === 0 || !canvasEl) return;

			const canvas = canvasEl.nativeElement;
			const ctx = canvas.getContext("2d");
			if (!ctx) return;

			const points = vel.points;
			const segments = vel.segments;

			// The bands reach past the fixes where the phone was silent.
			const firstTs = Math.min(points[0].ts, segments[0]?.startTs ?? points[0].ts);
			const lastTs = Math.max(points[points.length - 1].ts, segments[segments.length - 1]?.endTs ?? 0);
			const totalDuration = lastTs - firstTs || 1;

			// Find max speed for Y scale
			const speeds = steadySpeeds(points);
			const maxSpeed = Math.max(20, ...speeds);

			// Set canvas size
			const dpr = window.devicePixelRatio || 1;
			const rect = canvas.getBoundingClientRect();
			canvas.width = rect.width * dpr;
			canvas.height = rect.height * dpr;
			ctx.scale(dpr, dpr);
			const w = rect.width;
			const h = rect.height;

			const padTop = 20;
			const padLeft = 40;
			const drawW = w - padLeft;
			const drawH = h - padTop - TIMES_H;

			const xPos = (ts: number) => padLeft + ((ts - firstTs) / totalDuration) * drawW;
			const yPos = (speed: number) => padTop + drawH - (speed / maxSpeed) * drawH;

			// Clear
			ctx.clearRect(0, 0, w, h);

			// Draw segment background bands
			for (const seg of segments) {
				const x1 = xPos(seg.startTs);
				const x2 = xPos(seg.endTs);
				ctx.fillStyle = modeStyle(effectiveMode(seg)).fill;
				ctx.fillRect(x1, padTop, x2 - x1, drawH);
			}

			// Draw Y-axis grid lines and labels
			ctx.strokeStyle = c.ink(0.08);
			ctx.fillStyle = c.ink(0.4);
			ctx.font = "11px sans-serif";
			ctx.textAlign = "right";
			const ySteps = maxSpeed > 100 ? 50 : maxSpeed > 30 ? 10 : 5;
			for (let s = 0; s <= maxSpeed; s += ySteps) {
				const y = yPos(s);
				ctx.beginPath();
				ctx.moveTo(padLeft, y);
				ctx.lineTo(w, y);
				ctx.stroke();
				ctx.fillText(`${s}`, padLeft - 4, y + 4);
			}

			// Draw speed line
			ctx.strokeStyle = c.line;
			ctx.lineWidth = 1.5;
			// A pointed corner reaches past its value, below zero too.
			ctx.lineJoin = "round";
			ctx.beginPath();
			for (let i = 0; i < points.length; i++) {
				const x = xPos(points[i].ts);
				const y = yPos(speeds[i]);
				if (i === 0) ctx.moveTo(x, y);
				else ctx.lineTo(x, y);
			}
			ctx.stroke();

			// On the clock of the timeline's own rows, so the two agree on a travel day.
			const ticks = clockTicks(firstTs * 1000, lastTs * 1000, drawW, (at) => wallClockInZone(at, displayTzAt(segments, at / 1000)));
			ctx.fillStyle = c.ink(0.4);
			drawTimes(ctx, ticks, (at) => xPos(at / 1000), w, h);
		});
	}

	ngOnDestroy(): void {
		this.resizeObs?.disconnect();
	}

	modeColor(mode: string): string {
		return modeStyle(mode).fill.replace(/[\d.]+\)$/, "0.6)");
	}

	modeLabel(mode: string): string {
		return modeStyle(mode).label;
	}
}
