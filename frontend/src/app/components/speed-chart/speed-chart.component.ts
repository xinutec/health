import { Component, effect, ElementRef, inject, input, type OnDestroy, signal, viewChild, ChangeDetectionStrategy } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { ChartTheme } from "../../chart-theme";
import { modeStyle } from "../../modes";
import { displayTzAt, effectiveMode, type VelocityData } from "../../services/health.service";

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
	timeLabels = signal<string[]>([]);
	uniqueModes = signal<string[]>([]);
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

			const firstTs = points[0].ts;
			const lastTs = points[points.length - 1].ts;
			const totalDuration = lastTs - firstTs || 1;

			// Find max speed for Y scale
			const maxSpeed = Math.max(20, ...points.map((p) => p.speed_kmh));

			// Set canvas size
			const dpr = window.devicePixelRatio || 1;
			const rect = canvas.getBoundingClientRect();
			canvas.width = rect.width * dpr;
			canvas.height = rect.height * dpr;
			ctx.scale(dpr, dpr);
			const w = rect.width;
			const h = rect.height;

			const padTop = 20;
			const padBottom = 8;
			const padLeft = 40;
			const drawW = w - padLeft;
			const drawH = h - padTop - padBottom;

			const xPos = (ts: number) => padLeft + ((ts - firstTs) / totalDuration) * drawW;
			const yPos = (speed: number) => padTop + drawH - (speed / maxSpeed) * drawH;

			// Clear
			ctx.clearRect(0, 0, w, h);

			// Draw segment background bands
			const modesSet = new Set<string>();
			for (const seg of segments) {
				const x1 = xPos(seg.startTs);
				const x2 = xPos(seg.endTs);
				ctx.fillStyle = modeStyle(effectiveMode(seg)).fill;
				ctx.fillRect(x1, padTop, x2 - x1, drawH);
				modesSet.add(seg.mode);
			}
			this.uniqueModes.set([...modesSet]);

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
			ctx.beginPath();
			for (let i = 0; i < points.length; i++) {
				const x = xPos(points[i].ts);
				const y = yPos(points[i].speed_kmh);
				if (i === 0) ctx.moveTo(x, y);
				else ctx.lineTo(x, y);
			}
			ctx.stroke();

			// Time labels — rendered in each label instant's covering-segment
			// displayTz ("as experienced", same rule as the timeline), so the
			// chart and the narrative never disagree on a travel day.
			const labelCount = 6;
			const labels: string[] = [];
			for (let i = 0; i <= labelCount; i++) {
				const ts = firstTs + (totalDuration * i) / labelCount;
				const d = new Date(ts * 1000);
				let label: string;
				try {
					label = d.toLocaleTimeString("en-GB", {
						hour: "2-digit",
						minute: "2-digit",
						timeZone: displayTzAt(segments, ts),
					});
				} catch {
					label = d.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" });
				}
				labels.push(label);
			}
			this.timeLabels.set(labels);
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
