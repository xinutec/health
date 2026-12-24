//! When the phone and the watch run out (`Verified.Geo.BatteryForecast`): the
//! readings of the last `HISTORY_DAYS`, and the local hours they span. The
//! phone's come from `motion_log.batt`, the watch's from `device_battery_log`.
//!
//! The phone forecasts from the last hour's pace where it has one; the watch
//! never does, as it reports whole percent every 15 minutes (the Lean module's
//! header has the backtest).

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use sqlx::MySqlPool;

use crate::lean;

/// The history a forecast reads: the window it was backtested on.
pub const HISTORY_DAYS: i64 = 28;

/// One device's forecast, as `batteryforecast` answers it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Forecast {
    pub level: f64,
    /// The latest reading's instant: the forecast counts from it.
    pub at_ts: i64,
    /// `draining`, `charging` or `full`.
    pub state: String,
    pub empty_at: Option<i64>,
    pub low: Option<i64>,
    pub high: Option<i64>,
    /// `pace` or `usual`.
    pub basis: Option<String>,
    pub days: u32,
}

/// Both devices; `None` for one without readings.
#[derive(Debug, Clone, Serialize)]
pub struct Both {
    pub phone: Option<Forecast>,
    pub watch: Option<Forecast>,
}

/// The phone's readings, `(ts, level)`.
/// ⚠ `ts` is `INT UNSIGNED` and `batt` `TINYINT UNSIGNED`: decoded at their width.
async fn phone_readings(pool: &MySqlPool, user_id: &str, since: i64) -> Result<Vec<(i64, f64)>> {
    let rows: Vec<(u32, u8)> = sqlx::query_as(
        "SELECT ts, batt FROM motion_log WHERE user_id = ? AND ts >= ? AND batt IS NOT NULL",
    )
    .bind(user_id)
    .bind(since)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading motion_log.batt for {user_id}"))?;
    Ok(rows
        .into_iter()
        .map(|(ts, b)| (i64::from(ts), f64::from(b)))
        .collect())
}

/// One device's forecast from `readings` over `hours`.
pub fn forecast(
    readings: &[(i64, f64)],
    hours: &[(i64, i64, i64)],
    pace: bool,
) -> Result<Option<Forecast>> {
    #[derive(Deserialize)]
    struct Wire {
        forecast: Option<Forecast>,
    }
    let req = serde_json::json!({
        "mode": "batteryforecast", "readings": readings, "hours": hours, "pace": pace,
    });
    let out = lean::serve(&req.to_string()).context("lean serve batteryforecast")?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("batteryforecast answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("batteryforecast: {e}");
    }
    let w: Wire = serde_json::from_value(v).context("batteryforecast answer has no `forecast`")?;
    Ok(w.forecast)
}

/// Both devices' forecasts at `now`, in the user's home zone.
pub async fn both(pool: &MySqlPool, user_id: &str, now: i64) -> Result<Both> {
    let tz = crate::sync_state::home_tz(pool, user_id).await?;
    let since = now - HISTORY_DAYS * 86_400;
    let hours = crate::timezone::local_hours(since, now + 1, &tz)?;
    let phone = phone_readings(pool, user_id, since).await?;
    let watch: Vec<(i64, f64)> =
        crate::watch_battery::load_with(pool, user_id, &tz, since, now + 1, true)
            .await?
            .into_iter()
            .map(|(ts, l)| (ts, l as f64))
            .collect();
    tokio::task::spawn_blocking(move || {
        let of = |readings: &[(i64, f64)], pace| match readings {
            [] => Ok(None),
            _ => forecast(readings, &hours, pace),
        };
        Ok(Both {
            phone: of(&phone, true)?,
            watch: of(&watch, false)?,
        })
    })
    .await
    .context("the Lean call panicked")?
}
