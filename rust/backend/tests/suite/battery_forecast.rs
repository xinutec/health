//! The battery forecast through the Lean worker, and the local hours it reads:
//! `Verified.Geo.BatteryForecast`'s `#guard`s settle the rule; these check the
//! wire and the zone table.

use backend::battery_forecast::forecast;
use backend::lean;
use backend::timezone::local_hours;

const T0: i64 = 1_767_225_600; // 2026-01-01T00:00:00Z, a London midnight

#[test]
fn a_dst_day_has_its_own_number_of_hours() {
    // 2026-10-25 in London: 01:00 is struck twice, so the day has 25 hours.
    let start = 1_792_882_800; // 2026-10-24T23:00:00Z = 00:00 BST
    let hours = local_hours(start, start + 25 * 3600, "Europe/London").unwrap();
    assert_eq!(hours.len(), 25);
    assert!(hours.windows(2).all(|w| w[0].2 == w[1].1), "contiguous");
    // The two 01:00 hours share their key: one hour of day.
    assert_eq!(hours[1].0, hours[2].0);
    // A half-hour zone's hours start on the half hour.
    let ist = local_hours(T0, T0 + 3 * 3600, "Asia/Kolkata").unwrap();
    assert_eq!(ist[1].1 % 3600, 1800);
}

#[test]
fn ten_steady_days_forecast_through_the_worker() {
    lean::init().expect("the Lean runtime must start");
    // Two points an hour for 23 hours, then charged, for ten days; now at 40.
    let mut readings: Vec<(i64, f64)> = (0..240)
        .map(|i| (T0 + 3600 * i, 100.0 - 2.0 * (i % 24) as f64))
        .collect();
    readings.push((T0 + 3600 * 240, 40.0));
    let hours = local_hours(T0, T0 + 3600 * 241, "Europe/London").unwrap();
    let f = forecast(&readings, &hours, false)
        .unwrap()
        .expect("a forecast");
    assert_eq!(f.state, "draining");
    assert_eq!(f.basis.as_deref(), Some("usual"));
    assert_eq!(f.days, 10);
    // Its middle inside its range, and the same answer twice: the draws are seeded.
    let (lo, mid, hi) = (f.low.unwrap(), f.empty_at.unwrap(), f.high.unwrap());
    assert!(lo <= mid && mid <= hi, "{lo} {mid} {hi}");
    assert_eq!(forecast(&readings, &hours, false).unwrap(), Some(f));
    // Charging says so, and forecasts nothing.
    readings.push((T0 + 3600 * 240 + 60, 45.0));
    let c = forecast(&readings, &hours, false)
        .unwrap()
        .expect("a forecast");
    assert_eq!((c.state.as_str(), c.empty_at), ("charging", None));
}
