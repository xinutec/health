//! Has each stream actually stopped arriving? A stream can stop with every run
//! exiting 0, so this checks that rows arrive rather than matching errors.

use anyhow::{Context, Result};

/// How stale one stream may be before something is wrong.
pub struct Freshness {
    pub table: &'static str,
    pub max_lag_days: i64,
    pub why: &'static str,
}

/// One bound per stream: daily streams same-day, `sleep` a night behind, `body`
/// up to ten days (irregular weigh-ins). Each is above measured normal, with the
/// observation in its `why`.
pub const FRESHNESS: &[Freshness] = &[
    Freshness {
        table: "body",
        max_lag_days: 45,
        why: "weigh-ins are irregular; 10 days behind and healthy when measured",
    },
    Freshness {
        table: "breathing_rate",
        max_lag_days: 3,
        why: "nightly, from Google; same-day when measured",
    },
    Freshness {
        table: "hrv_daily",
        max_lag_days: 3,
        why: "nightly, from Google; same-day when measured",
    },
    Freshness {
        table: "skin_temperature",
        max_lag_days: 3,
        why: "nightly, from Google; same-day when measured",
    },
    Freshness {
        table: "spo2_daily",
        max_lag_days: 3,
        why: "nightly, from Google; same-day when measured",
    },
    Freshness {
        table: "daily_activity",
        max_lag_days: 3,
        why: "daily; same-day when measured. ⚠ THE ONE THIS EXISTS FOR — it died silently for an hour on 2026-08-28 while health-sync exited 0 every run",
    },
    Freshness {
        table: "daily_activity.steps",
        max_lag_days: 3,
        why: "⚠ A COLUMN, NOT A TABLE, and the only one here. From the 2026-09-01 cutover Fitbit stops writing steps and Google starts, so a Google failure leaves a row that Fitbit still created from its own seven columns — the DATE arrives, the STEPS do not, and the table-level check above passes on a day with no step count in it",
    },
    Freshness {
        table: "sleep",
        max_lag_days: 4,
        why: "nightly, one night behind when measured; a missed night is normal",
    },
    Freshness {
        table: "heart_rate_zones",
        max_lag_days: 3,
        why: "daily; same-day when measured. See #1223, the early rows are junk",
    },
    Freshness {
        table: "heart_rate_intraday",
        max_lag_days: 3,
        why: "continuous; same-day when measured",
    },
    Freshness {
        table: "hrv_intraday",
        max_lag_days: 3,
        why: "per main sleep; same-day when measured",
    },
    Freshness {
        table: "steps_intraday",
        max_lag_days: 3,
        why: "continuous; same-day when measured",
    },
    Freshness {
        table: "daily_activity.active_minutes",
        max_lag_days: 3,
        why: "A COLUMN, as steps: from Google's active-minutes rollup since 2026-10-02 (#260), the summary card's number; same-day when measured. A Google failure leaves the row and loses the minutes",
    },
    Freshness {
        table: "device_battery_log",
        max_lag_days: 3,
        why: "the watch's last sync from Google's pairedDevices (#260), and a decode's inputs_through; same-day when measured",
    },
    Freshness {
        table: "spo2_intraday",
        max_lag_days: 3,
        why: "nightly readings from Google since 2026-10-02 (#1886); same-day when measured",
    },
    Freshness {
        table: "google_points",
        max_lag_days: 3,
        why: "the raw archive's daily sync, activity level every minute (#1886); same-day when measured",
    },
    Freshness {
        table: "exercise_sessions",
        max_lag_days: 14,
        why: "a session per recorded or detected workout (#1886): the Fit app logs most walks, but a still week is possible, so looser than the daily streams",
    },
];

/// Why this stream is not arriving, or `None` if fine. An empty table (`lag`
/// `None`) is maximally stale, and a table missing from [`FRESHNESS`] fails
/// too, so nothing goes unwatched.
pub fn stale_reason(table: &str, lag: Option<i64>) -> Option<String> {
    let Some(rule) = FRESHNESS.iter().find(|f| f.table == table) else {
        return Some(format!("{table}: no freshness bound — unwatched"));
    };
    match lag {
        None => Some(format!("{table}: EMPTY, no rows at all")),
        Some(d) if d > rule.max_lag_days => Some(format!(
            "{table}: {d} days behind, bound {} ({})",
            rule.max_lag_days, rule.why
        )),
        Some(_) => None,
    }
}

/// Why the phone's fixes are not arriving, or `None` if they are. It reports at least
/// once an hour, so it is stale within hours (`Verified.Owntracks.silentSince`), where
/// every other stream has days.
pub fn phone_reason(last: Option<i64>, now: i64) -> Result<Option<String>> {
    let Some(last) = last else {
        return Ok(Some("phone: EMPTY, no fix at all".to_string()));
    };
    Ok(crate::lean::phone_silent_since(last, now)?.map(|since| {
        format!(
            "phone: no fix for {} hours (since {})",
            (now - since) / 3600,
            utc(since),
        )
    }))
}

/// A walk long enough to show whether its fixes carry a speed.
const WALK_MIN_S: i64 = 300;
const WALK_MIN_FIXES: i64 = 5;
/// So many walks in a row without any speed say that the phone's GPS is dead. With a live
/// one 7 of 325 walks had none, and never two in a row.
const WALKS_WITHOUT_SPEED: i64 = 3;

/// The last fix that carried a speed, and how many walks there were since. A position by
/// Wi-Fi or cell has none, and goes on coming when the GPS is dead.
pub async fn walks_without_speed(
    pool: &sqlx::MySqlPool,
    user_id: &str,
) -> Result<Option<(i64, i64)>> {
    let last: Option<u32> = sqlx::query_scalar(
        "SELECT ts FROM motion_log WHERE user_id = ? AND vel IS NOT NULL ORDER BY ts DESC LIMIT 1",
    )
    .bind(user_id)
    .fetch_optional(pool)
    .await
    .with_context(|| format!("reading the last speed of {user_id}'s phone"))?;
    let Some(last) = last else { return Ok(None) };
    let walks: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM decoded_days d, JSON_TABLE(d.segments_json, '$[*]' COLUMNS ( \
             mode VARCHAR(16) PATH '$.mode', \
             s BIGINT PATH '$.startTs', \
             e BIGINT PATH '$.endTs')) w \
         WHERE d.user_id = ? AND d.date >= DATE(FROM_UNIXTIME(? - 86400)) AND w.mode = 'walking' \
           AND w.s > ? AND w.e - w.s >= ? \
           AND (SELECT COUNT(*) FROM motion_log m \
                WHERE m.user_id = d.user_id AND m.ts BETWEEN w.s AND w.e) >= ?",
    )
    .bind(user_id)
    .bind(last)
    .bind(last)
    .bind(WALK_MIN_S)
    .bind(WALK_MIN_FIXES)
    .fetch_one(pool)
    .await
    .with_context(|| format!("counting {user_id}'s walks since the last speed"))?;
    Ok(Some((i64::from(last), walks)))
}

/// Why the phone's GPS counts as dead, or `None` while it lives or too little was walked to
/// say. A phone that never sent a speed is not judged.
pub fn gps_reason(seen: Option<(i64, i64)>) -> Option<String> {
    let (last, walks) = seen?;
    (walks >= WALKS_WITHOUT_SPEED).then(|| {
        format!(
            "phone GPS: no fix has had a speed since {}, over {walks} walks: its positions \
             come from Wi-Fi and cell; restarting the phone may help",
            utc(last)
        )
    })
}

/// The day's verdict: one error that names every problem, so that none hides another.
/// `unreachable` is why no message would reach the phone.
pub fn verdict(stale: &[String], unreachable: Option<&anyhow::Error>) -> Result<()> {
    let mut problems = Vec::new();
    if !stale.is_empty() {
        problems.push(format!(
            "{} stream(s) not arriving: {}",
            stale.len(),
            stale.join(", ")
        ));
    }
    if let Some(e) = unreachable {
        problems.push(format!("no message would reach the phone: {e:#}"));
    }
    anyhow::ensure!(problems.is_empty(), "{}", problems.join("; "));
    Ok(())
}

fn utc(ts: i64) -> String {
    chrono::DateTime::from_timestamp(ts, 0)
        .map_or_else(|| ts.to_string(), |t| t.format("%F %H:%M UTC").to_string())
}
