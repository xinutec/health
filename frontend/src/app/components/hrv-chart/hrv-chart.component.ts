import { Component, inject, input, effect, ChangeDetectionStrategy, signal } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { BaseChartDirective } from "ng2-charts";
import type { ChartConfiguration } from "chart.js";
import type { HrvDay } from "../../services/health.service";
import { ChartTheme, GRID, TICK, faded, formatDay } from "../../chart-theme";

// An RMSSD of 0 ms is no reading: a gap, not a point on the axis.
const rmssd = (v: number | string | null): number | null => {
  const n = v == null ? Number.NaN : Number(v);
  return Number.isFinite(n) && n > 0 ? n : null;
};

@Component({
  selector: "app-hrv-chart",
  standalone: true,
  imports: [MatCardModule, BaseChartDirective],
  templateUrl: "./hrv-chart.component.html",
  changeDetection: ChangeDetectionStrategy.OnPush,
})
export class HrvChartComponent {
  private readonly colours = inject(ChartTheme).colours;
  readonly hrv = input<HrvDay[]>([]);

  private static readonly PAD = 2;
  private static readonly MIN_SPAN = 10;

  readonly chartData = signal<ChartConfiguration<"line">["data"]>({ labels: [], datasets: [] });
  readonly chartOptions = signal<ChartConfiguration<"line">["options"]>(this.buildOptions(0, 80));

  private buildOptions(min: number, max: number): ChartConfiguration<"line">["options"] {
    return {
      responsive: true,
      maintainAspectRatio: true,
      plugins: {
        legend: { display: true, labels: { color: this.colours().ink(TICK) } },
        // `ctx.raw` is whatever went into the dataset, typed `unknown` by
        // Chart.js. Asserting `number` and calling .toFixed on a null gap
        // throws inside the tooltip, which kills the chart, not just the label.
        tooltip: {
          callbacks: {
            label: (ctx) =>
              typeof ctx.raw === "number"
                ? `${ctx.dataset.label}: ${ctx.raw.toFixed(1)} ms`
                : `${ctx.dataset.label}: —`,
          },
        },
      },
      scales: {
        x: { ticks: { color: this.colours().ink(TICK) }, grid: { display: false } },
        y: {
          ticks: { color: this.colours().ink(TICK), callback: (v) => `${v} ms` },
          grid: { color: this.colours().ink(GRID) },
          min,
          max,
        },
      },
    };
  }

  constructor() {
    effect(() => {
      const c = this.colours();
      const data = this.hrv();
      const dailyVals = data.map((d) => rmssd(d.daily_rmssd));
      const deepVals = data.map((d) => rmssd(d.deep_rmssd));
      const allVals = [...dailyVals, ...deepVals].filter((v): v is number => v != null);
      if (allVals.length === 0) {
        this.chartData.set({ labels: [], datasets: [] });
        return;
      }

      let lo = Math.floor(Math.min(...allVals) - HrvChartComponent.PAD);
      let hi = Math.ceil(Math.max(...allVals) + HrvChartComponent.PAD);
      const span = hi - lo;
      if (span < HrvChartComponent.MIN_SPAN) {
        const grow = (HrvChartComponent.MIN_SPAN - span) / 2;
        lo = Math.floor(lo - grow);
        hi = Math.ceil(hi + grow);
      }
      this.chartOptions.set(this.buildOptions(Math.max(0, lo), hi));

      this.chartData.set({
        labels: data.map((d) => formatDay(d.date)),
        datasets: [
          {
            label: "Daily RMSSD",
            data: dailyVals,
            borderColor: c.purple,
            backgroundColor: faded(c.purple, 0.1),
            fill: true,
            tension: 0.3,
            pointRadius: 3,
          },
          {
            label: "Deep sleep RMSSD",
            data: deepVals,
            borderColor: c.blue,
            backgroundColor: faded(c.blue, 0.08),
            fill: true,
            tension: 0.3,
            pointRadius: 3,
          },
        ],
      });
    });
  }
}
