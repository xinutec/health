//! Render the table endpoints' rows against production.
//!
//! ⚠ The only check of the decode: `tests/suite/row_json.rs` pins the rules,
//! but a `MySqlRow` needs a server, so only this puts real DECIMAL, DATETIME and
//! ENUM rows through the decoder.
//!
//! ```text
//! scripts/prod-db.sh backend rows-check <user> <since> <date> > /tmp/rs.txt
//! ```
//!
//! `kubectl` writes chatter to stdout, so filter to the endpoint lines. Capture
//! both sides in one session: today's rows are still syncing, and a sync
//! between captures looks like a rendering difference.

use anyhow::{Context, Result};
use sqlx::{MySqlPool, Row};

use crate::google::health::SleepLogId;
use crate::routes::tables::{
    sql_heartrate_intraday, sql_night, sql_sleep_select, sql_sleep_stages,
};
use crate::{lean, row_json};

/// Print one line per endpoint: `<name>\t<rows as compact JSON>`.
pub async fn run(pool: &MySqlPool, user: &str, since: &str, date: &str) -> Result<()> {
    let mut failures = 0usize;

    // A fn-local literal array, not `routes::tables`' consts, so
    // `DL-SQLX-SCHEMA-TRUTH` can check every query against the schema.
    let queries: [(&str, &str); 8] = [
        (
            "activity",
            "SELECT * FROM daily_activity WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
        (
            "sleep",
            concat!(
                sql_sleep_select!(),
                " WHERE user_id = ? AND date >= ? ORDER BY date"
            ),
        ),
        (
            "heartrate/zones",
            "SELECT * FROM heart_rate_zones WHERE user_id = ? AND date >= ? ORDER BY date, zone_name",
        ),
        (
            "body",
            "SELECT * FROM body WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
        (
            "spo2",
            "SELECT * FROM spo2_daily WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
        (
            "hrv",
            "SELECT * FROM hrv_daily WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
        (
            "breathing",
            "SELECT * FROM breathing_rate WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
        (
            "temperature",
            "SELECT * FROM skin_temperature WHERE user_id = ? AND date >= ? ORDER BY date",
        ),
    ];

    // Checked here, at the moment of use. A parity run that queried something
    // other than what serves would prove nothing and would look exactly as
    // green, so the duplication above is refused rather than trusted.
    let serving: [&str; 8] = [
        crate::routes::tables::SQL_ACTIVITY,
        crate::routes::tables::SQL_SLEEP,
        crate::routes::tables::SQL_HEARTRATE_ZONES,
        crate::routes::tables::SQL_BODY,
        crate::routes::tables::SQL_SPO2,
        crate::routes::tables::SQL_HRV,
        crate::routes::tables::SQL_BREATHING,
        crate::routes::tables::SQL_TEMPERATURE,
    ];
    for (i, (name, sql)) in queries.iter().enumerate() {
        anyhow::ensure!(
            *sql == serving[i],
            "{name}: rows-check would query something the route does not serve.\n               rows-check: {sql}\n  route:      {}",
            serving[i]
        );
    }

    for (name, sql) in queries {
        let rows = sqlx::query(sql)
            .bind(user)
            .bind(since)
            .fetch_all(pool)
            .await
            .with_context(|| format!("{name}: query"))?;
        // An unmapped column type fails here rather than serving a response
        // with a field quietly missing, which is what the refusal in
        // `Verified.RowShape` is for.
        failures += emit(name, row_json::rows_to_json(&rows))?;
    }

    // `sleep/stages` resolves its main-sleep log first, as the endpoint does. Both
    // queries are the route's own macros, so they cannot drift; the arrays above
    // hold copies and are compared.
    let log = sqlx::query(sql_night!())
        .bind(user)
        .bind(date)
        .fetch_optional(pool)
        .await
        .context("sleep/stages: main sleep log")?;
    let stages = match log {
        None => Vec::new(),
        Some(row) => {
            let log_id: SleepLogId = row.try_get("log_id").context("sleep.log_id")?;
            sqlx::query(sql_sleep_stages!())
                .bind(user)
                .bind(log_id)
                .fetch_all(pool)
                .await
                .context("sleep/stages: stages")?
        }
    };
    failures += emit("sleep/stages", row_json::rows_to_json(&stages))?;

    // The one whole-table read binds only the user.
    anyhow::ensure!(
        "SELECT * FROM sync_state WHERE user_id = ?" == crate::routes::tables::SQL_SYNC_STATE,
        "sync-state: rows-check would query something the route does not serve"
    );
    let rows = sqlx::query("SELECT * FROM sync_state WHERE user_id = ?")
        .bind(user)
        .fetch_all(pool)
        .await
        .context("sync-state: query")?;
    failures += emit("sync-state", row_json::rows_to_json(&rows))?;

    let next = lean::next_day(date)?;
    let hr = sqlx::query(sql_heartrate_intraday!())
        .bind(user)
        .bind(date)
        .bind(&next)
        .fetch_all(pool)
        .await
        .context("heartrate/intraday: query")?;
    failures += emit("heartrate/intraday", row_json::rows_to_json(&hr))?;

    // `/me`'s status read, which is `fetch_optional` and therefore answers
    // `not_linked` by absence. Included here so the parity diff covers the one
    // endpoint whose answer is computed from a missing row.
    let statuses: [(&str, &str); 1] = [(
        "me/nextcloud",
        "SELECT status FROM nc_credentials WHERE user_id = ?",
    )];
    for (name, sql) in statuses {
        let row: Option<Option<String>> = sqlx::query_scalar(sql)
            .bind(user)
            .fetch_optional(pool)
            .await
            .with_context(|| format!("{name}: query"))?;
        let (status, linked) =
            lean::connection_status(row.as_ref().map(|s| s.as_deref().unwrap_or("")))?;
        println!(
            "{name}\t{}",
            serde_json::to_string(&serde_json::json!({ "status": status, "linked": linked }))?
        );
    }

    if failures > 0 {
        anyhow::bail!("{failures} endpoint(s) could not be rendered");
    }
    Ok(())
}

/// Print one endpoint's line. Returns 1 when it could not be rendered — the
/// failure is printed and counted rather than thrown, so one unmapped column
/// does not hide the other nine endpoints' output.
fn emit(name: &str, rendered: Result<Vec<serde_json::Value>>) -> Result<usize> {
    match rendered {
        Ok(v) => {
            println!("{name}\t{}", serde_json::to_string(&v)?);
            Ok(0)
        }
        Err(e) => {
            println!("{name}\tERROR {e:#}");
            Ok(1)
        }
    }
}
