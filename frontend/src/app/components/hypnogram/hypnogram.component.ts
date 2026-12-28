import { Component, effect, ElementRef, inject, input, type OnDestroy, signal, viewChild, ChangeDetectionStrategy } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { type ChartColours, ChartTheme, drawTimes, GRID, TICK, TIMES_H } from "../../chart-theme";
import type { SleepStage } from "../../services/health.service";
import { clockAt, clockTicks } from "../../time-utils";

// Y positions: Awake at top, Deep at bottom
const STAGE_Y: Record<string, number> = {
  wake: 0, awake: 0,
  rem: 1, restless: 1,
  light: 2, asleep: 2,
  deep: 3,
};

const STAGE_COLORS: Record<string, keyof ChartColours["stages"]> = {
  wake: "awake", awake: "awake",
  rem: "rem", restless: "awake",
  light: "light", asleep: "light",
  deep: "deep",
};

const STAGE_LABELS = ["Awake", "REM", "Light", "Deep"];

@Component({
  selector: "app-hypnogram",
  standalone: true,
  imports: [MatCardModule],
  templateUrl: './hypnogram.component.html',
  changeDetection: ChangeDetectionStrategy.OnPush,
  styleUrl: './hypnogram.component.scss',
})
export class HypnogramComponent implements OnDestroy {
  private readonly colours = inject(ChartTheme).colours;
  readonly stages = input<SleepStage[]>([]);
  readonly canvasRef = viewChild<ElementRef<HTMLCanvasElement>>("canvas");
  /** Bumped by the ResizeObserver to re-run the draw effect when the
   *  canvas resizes — including 0→visible after this tab is shown,
   *  which is when a day switched on another tab left it blank. */
  private readonly redrawTick = signal(0);
  private resizeObs: ResizeObserver | null = null;

  constructor() {
    effect(() => {
      this.redrawTick();
      const c = this.colours();
      const data = this.stages();
      const canvasEl = this.canvasRef();
      if (canvasEl && !this.resizeObs) {
        this.resizeObs = new ResizeObserver(() => this.redrawTick.update((n) => n + 1));
        this.resizeObs.observe(canvasEl.nativeElement.parentElement ?? canvasEl.nativeElement);
      }
      if (data.length === 0 || !canvasEl) return;

      const canvas = canvasEl.nativeElement;
      const ctx = canvas.getContext("2d");
      if (!ctx) return;

      // Geometry in instants, labels on his clock: over a zone change the clock's own
      // difference counts the shift as time asleep.
      const instant = (s: SleepStage): number => Date.parse(s.ts_utc);

      const firstTime = instant(data[0]);
      const stageEnds = data.map((s, i) =>
        i < data.length - 1 ? instant(data[i + 1]) : instant(s) + s.duration_seconds * 1000,
      );
      const totalMs = stageEnds[stageEnds.length - 1] - firstTime;

      // Set canvas size
      const dpr = window.devicePixelRatio || 1;
      const rect = canvas.getBoundingClientRect();
      canvas.width = rect.width * dpr;
      canvas.height = rect.height * dpr;
      ctx.scale(dpr, dpr);
      const w = rect.width;
      const h = rect.height;

      const padTop = 8;
      const padLeft = 48;
      const laneH = (h - padTop - TIMES_H) / STAGE_LABELS.length;
      const xPos = (at: number): number => padLeft + ((at - firstTime) / totalMs) * (w - padLeft);

      // Clear
      ctx.clearRect(0, 0, w, h);

      // The lanes, each with its name.
      ctx.strokeStyle = c.ink(GRID);
      ctx.fillStyle = c.ink(TICK);
      ctx.font = "12px sans-serif";
      ctx.textAlign = "right";
      ctx.lineWidth = 1;
      STAGE_LABELS.forEach((label, i) => {
        const y = padTop + i * laneH + laneH / 2;
        ctx.beginPath();
        ctx.moveTo(padLeft, y);
        ctx.lineTo(w, y);
        ctx.stroke();
        ctx.fillText(label, padLeft - 8, y + 4);
      });
      ctx.font = "11px sans-serif";
      drawTimes(ctx, clockTicks(firstTime, firstTime + totalMs, w - padLeft, (at) => clockAt(data, at)), xPos, w, h);

      // Draw each stage as a filled rectangle in its lane
      for (let i = 0; i < data.length; i++) {
        const stage = data[i];
        const stageStart = instant(stage);
        const stageEnd = stageEnds[i];

        const x1 = xPos(stageStart);
        const x2 = xPos(stageEnd);
        const level = STAGE_Y[stage.stage] ?? 2;
        const color = c.stages[STAGE_COLORS[stage.stage] ?? "light"];

        const y = padTop + level * laneH + 2;
        const barH = laneH - 4;

        ctx.fillStyle = color;
        ctx.fillRect(x1, y, Math.max(x2 - x1, 1), barH);
      }

      // Draw connecting lines between stages
      ctx.strokeStyle = c.ink(0.3);
      ctx.lineWidth = 1;
      for (let i = 1; i < data.length; i++) {
        const prev = data[i - 1];
        const curr = data[i];
        const prevLevel = STAGE_Y[prev.stage] ?? 2;
        const currLevel = STAGE_Y[curr.stage] ?? 2;
        if (prevLevel !== currLevel) {
          const prevEnd = stageEnds[i - 1];
          const x = xPos(prevEnd);
          const y1 = padTop + prevLevel * laneH + laneH / 2;
          const y2 = padTop + currLevel * laneH + laneH / 2;
          ctx.beginPath();
          ctx.moveTo(x, y1);
          ctx.lineTo(x, y2);
          ctx.stroke();
        }
      }
    });
  }

  ngOnDestroy(): void {
    this.resizeObs?.disconnect();
  }
}
