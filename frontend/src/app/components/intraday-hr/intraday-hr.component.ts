import { Component, computed, inject, input, effect, ChangeDetectionStrategy, signal } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { BaseChartDirective } from "ng2-charts";
import type { ChartConfiguration } from "chart.js";
import type { HeartRatePoint } from "../../services/health.service";
import { ChartTheme, GRID, TICK, faded } from "../../chart-theme";
import { wallClockInZone } from "../../time-utils";

@Component({
  selector: "app-intraday-hr",
  standalone: true,
  imports: [MatCardModule, BaseChartDirective],
  templateUrl: './intraday-hr.component.html',
  changeDetection: ChangeDetectionStrategy.OnPush,
  styleUrl: './intraday-hr.component.scss',
})
export class IntradayHrComponent {
  private readonly colours = inject(ChartTheme).colours;
  readonly points = input<HeartRatePoint[]>([]);

  readonly chartData = signal<ChartConfiguration<"line">["data"]>({ labels: [], datasets: [] });
  readonly chartOptions = computed((): ChartConfiguration<"line">["options"] => ({
    responsive: true,
    maintainAspectRatio: true,
    plugins: { legend: { display: false } },
    elements: { point: { radius: 0 } },
    scales: {
      x: {
        ticks: { color: this.colours().ink(TICK), maxTicksLimit: 12 },
        grid: { display: false },
      },
      y: {
        ticks: { color: this.colours().ink(TICK) },
        grid: { color: this.colours().ink(GRID) },
        suggestedMin: 40,
      },
    },
  }));

  constructor() {
    effect(() => {
      const c = this.colours();
      const data = this.points();
      if (data.length === 0) return;

      // Downsample to every 5 minutes for performance
      const sampled = data.filter((_, i) => i % 5 === 0);

      this.chartData.set({
        // The instant, put back on the clock he was living by. ⚠ The API
        // serves no wall-clock string to read the label off (#1532).
        labels: sampled.map((p) => wallClockInZone(Date.parse(p.ts_utc), p.tz)),
        datasets: [{
          data: sampled.map((p) => p.bpm),
          borderColor: c.red,
          backgroundColor: faded(c.red, 0.08),
          fill: true,
          tension: 0.2,
          borderWidth: 1.5,
        }],
      });
    });
  }
}
