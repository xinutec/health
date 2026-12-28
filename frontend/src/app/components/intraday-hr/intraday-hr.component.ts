import { Component, computed, inject, input, ChangeDetectionStrategy } from "@angular/core";
import { MatCardModule } from "@angular/material/card";
import { BaseChartDirective } from "ng2-charts";
import type { ChartConfiguration } from "chart.js";
import type { HeartRatePoint } from "../../services/health.service";
import { ChartTheme, GRID, TICK, faded } from "../../chart-theme";
import { clockAt, clockTicks } from "../../time-utils";
import { heartRateLine } from "./intraday-hr.logic";

/** The day's heart rate, by time: the hours the watch was off are as wide as any and
 *  empty. */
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
  private readonly line = computed(() => heartRateLine(this.points()));

  readonly chartData = computed((): ChartConfiguration<"line">["data"] => {
    const c = this.colours();
    return {
      datasets: [{
        data: this.line(),
        borderColor: c.red,
        backgroundColor: faded(c.red, 0.08),
        fill: true,
        tension: 0.2,
        borderWidth: 1.5,
      }],
    };
  });

  readonly chartOptions = computed((): ChartConfiguration<"line">["options"] => {
    const points = this.points();
    const line = this.line();
    return {
      responsive: true,
      maintainAspectRatio: true,
      plugins: {
        legend: { display: false },
        tooltip: { callbacks: { title: (items) => (items[0] ? clockAt(points, items[0].parsed.x ?? 0) : "") } },
      },
      elements: { point: { radius: 0 } },
      scales: {
        x: {
          type: "linear",
          min: line[0]?.x,
          max: line[line.length - 1]?.x,
          afterBuildTicks: (axis) => {
            axis.ticks = clockTicks(axis.min, axis.max, axis.width, (at) => clockAt(points, at)).map((t) => ({ value: t.at }));
          },
          ticks: {
            color: this.colours().ink(TICK),
            callback: (at) => clockAt(points, Number(at)),
          },
          grid: { display: false },
        },
        y: {
          ticks: { color: this.colours().ink(TICK) },
          grid: { color: this.colours().ink(GRID) },
          suggestedMin: 40,
        },
      },
    };
  });
}
