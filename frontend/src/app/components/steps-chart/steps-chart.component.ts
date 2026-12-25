import { Component, computed, inject, input, effect, ChangeDetectionStrategy, signal } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { BaseChartDirective } from "ng2-charts";
import type { ChartConfiguration } from "chart.js";
import type { ActivityDay } from "../../services/health.service";
import { ChartTheme, GRID, TICK } from "../../chart-theme";

@Component({
  selector: "app-steps-chart",
  standalone: true,
  imports: [MatCardModule, BaseChartDirective],
  templateUrl: './steps-chart.component.html',
  changeDetection: ChangeDetectionStrategy.OnPush,
})
export class StepsChartComponent {
  private readonly colours = inject(ChartTheme).colours;
  readonly activity = input<ActivityDay[]>([]);

  readonly chartData = signal<ChartConfiguration<"bar">["data"]>({ labels: [], datasets: [] });
  readonly chartOptions = computed((): ChartConfiguration<"bar">["options"] => ({
    responsive: true,
    maintainAspectRatio: true,
    plugins: { legend: { display: false } },
    scales: {
      x: { ticks: { color: this.colours().ink(TICK) }, grid: { display: false } },
      y: { ticks: { color: this.colours().ink(TICK) }, grid: { color: this.colours().ink(GRID) } },
    },
  }));

  constructor() {
    effect(() => {
      const c = this.colours();
      const data = this.activity();
      this.chartData.set({
        labels: data.map((d) => formatDay(d.date)),
        datasets: [{
          data: data.map((d) => d.steps),
          backgroundColor: c.primary,
          borderRadius: 3,
        }],
      });
    });
  }
}

function formatDay(date: string): string {
  return new Date(date).toLocaleDateString("en", { month: "short", day: "numeric" });
}
