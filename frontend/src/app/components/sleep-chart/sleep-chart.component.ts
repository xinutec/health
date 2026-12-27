import { Component, computed, inject, input, effect, ChangeDetectionStrategy, signal } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { BaseChartDirective } from "ng2-charts";
import type { ChartConfiguration } from "chart.js";
import type { SleepLog } from "../../services/health.service";
import { ChartTheme, GRID, TICK, formatDay } from "../../chart-theme";
import { nights } from "../dashboard/day-selection";

@Component({
  selector: "app-sleep-chart",
  standalone: true,
  imports: [MatCardModule, BaseChartDirective],
  templateUrl: './sleep-chart.component.html',
  changeDetection: ChangeDetectionStrategy.OnPush,
})
export class SleepChartComponent {
  private readonly colours = inject(ChartTheme).colours;
  readonly sleep = input<SleepLog[]>([]);

  readonly chartData = signal<ChartConfiguration<"bar">["data"]>({ labels: [], datasets: [] });
  readonly chartOptions = computed((): ChartConfiguration<"bar">["options"] => ({
    responsive: true,
    maintainAspectRatio: true,
    plugins: {
      legend: { labels: { color: this.colours().ink(TICK) } },
    },
    scales: {
      x: { stacked: true, ticks: { color: this.colours().ink(TICK) }, grid: { display: false } },
      y: {
        stacked: true,
        ticks: { color: this.colours().ink(TICK), callback: (v) => `${v}h` },
        grid: { color: this.colours().ink(GRID) },
      },
    },
  }));

  constructor() {
    effect(() => {
      const c = this.colours();
      const main = nights(this.sleep());
      const toHours = (mins: number | null) => (mins ?? 0) / 60;

      this.chartData.set({
        labels: main.map((s) => formatDay(s.date)),
        datasets: [
          { label: "Deep", data: main.map((s) => toHours(s.minutes_deep)), backgroundColor: c.deepBlue, borderRadius: 2 },
          { label: "Light", data: main.map((s) => toHours(s.minutes_light)), backgroundColor: c.blue, borderRadius: 2 },
          { label: "REM", data: main.map((s) => toHours(s.minutes_rem)), backgroundColor: c.purple, borderRadius: 2 },
          { label: "Awake", data: main.map((s) => toHours(s.minutes_wake)), backgroundColor: c.amber, borderRadius: 2 },
        ],
      });
    });
  }
}
