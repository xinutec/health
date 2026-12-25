//! Whether a day's stored decode still stands for its inputs, and the queue a
//! stale day waits in.
//!
//! A decode records what it saw: `steps_through`, the watch's steps (complete
//! only to its last sync), and `inputs_through`, the day itself. The two are one
//! instant while the watch syncs. A watch left at home goes silent while the
//! phone keeps reporting: the day then goes on without its steps, and
//! `inputs_through` follows the phone. A decode is stale once the watch has
//! synced further than it saw, or — the watch silent — the phone has reported a
//! sync period past it; it is missing without a current `CLASSIFIER_VERSION`
//! row. A served read queues such a day (`osm_fetch_queue`, kind `decode`);
//! `watch-decode-queue` decodes requested days, then the newest stale one.
//!
//! A day in progress is decoded through its last observation and no further
//! (`observed_through`; `Verified.Hsmm.Observation.observedMinutes`): such a
//! decode is stale once the day is over, whatever the watch did. A read of
//! it also finds it stale once the phone is `VIEW_REFRESH_S` ahead of that
//! end: a walk or a ride somebody is looking at does not wait for the watch.
use anyhow::{Context, Result};
use sqlx::MySqlPool;

use crate::classification_inputs::CLASSIFIER_VERSION;

/// The queue kind a stale day waits under.
pub const QUEUE_KIND: &str = "decode";

pub fn queue_key(user_id: &str, date: &str) -> String {
    format!("{user_id}|{date}")
}

pub fn parse_key(key: &str) -> Option<(String, String)> {
    let (user, date) = key.split_once('|')?;
    Some((user.to_string(), date.to_string()))
}

/// How often the watch syncs through the phone (`device_battery_log`: 96 rows a
/// day).
pub const WATCH_SYNC_PERIOD_S: i64 = 900;
/// The watch is silent, not late, once the phone has reported this far past
/// its last sync: two periods, so one missed sync is not silence.
pub const WATCH_SILENT_AFTER_S: i64 = 2 * WATCH_SYNC_PERIOD_S;

/// What a day's inputs are complete to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reach {
    /// The day as a decode may read it: the watch's reach, or the phone's when
    /// the watch is silent.
    pub inputs: i64,
    /// The watch's steps: the earliest of the day's end, its last sync (none on
    /// record: nothing lags behind `now`) and `now`.
    pub steps: i64,
    /// The day is over: a decode made while it was in progress covers only
    /// part of it.
    pub over: bool,
}

/// `last_report` is the phone's newest fix, whenever it was.
pub fn reach(
    day_end_utc: i64,
    steps_through: Option<i64>,
    last_report: Option<i64>,
    now: i64,
) -> Reach {
    let steps = day_end_utc.min(steps_through.unwrap_or(now)).min(now);
    let phone = last_report.map(|t| day_end_utc.min(t).min(now));
    let inputs = match phone {
        Some(p) if p > steps + WATCH_SILENT_AFTER_S => p,
        _ => steps,
    };
    Reach {
        inputs,
        steps,
        over: now >= day_end_utc,
    }
}

/// Whether a decode that saw `stored` still stands for `reach`. A row from
/// before `steps_through` was recorded saw its steps to `inputs_through`. The
/// phone moves the day on a sync period at a time, as the watch would. One
/// that ended at `observed_through`, the day then in progress, does not
/// outlive the day.
pub fn stands(
    stored_inputs: i64,
    stored_steps: Option<i64>,
    observed_through: Option<i64>,
    reach: Reach,
) -> bool {
    !(reach.over && observed_through.is_some())
        && stored_steps.unwrap_or(stored_inputs) >= reach.steps
        && reach.inputs - stored_inputs < WATCH_SYNC_PERIOD_S
}

/// How far the phone's newest fix may run past the end of a day in progress's
/// decode before a read has it decoded again. A cost setting: each decode is
/// seconds of the worker's one CPU, spent only while somebody reads the day.
pub const VIEW_REFRESH_S: i64 = 300;

/// [`VIEW_REFRESH_S`] for a read of what the owner is doing now, while the
/// decode has them moving: a ride begun on a walk is seen in a minute or two,
/// not five. Spent only on the way, so a day still costs a few decodes.
pub const MOVING_REFRESH_S: i64 = 60;

/// Whether a decode that ended at `observed_through` is behind the phone's
/// newest fix by a reader's measure. A whole-day decode never is.
pub fn behind_the_phone(observed_through: Option<i64>, newest_fix: Option<i64>) -> bool {
    behind_by(observed_through, newest_fix, VIEW_REFRESH_S)
}

/// [`behind_the_phone`] for the owner's now: sooner while `moving`.
pub fn now_behind(observed_through: Option<i64>, newest_fix: Option<i64>, moving: bool) -> bool {
    let after = if moving {
        MOVING_REFRESH_S
    } else {
        VIEW_REFRESH_S
    };
    behind_by(observed_through, newest_fix, after)
}

fn behind_by(observed_through: Option<i64>, newest_fix: Option<i64>, after: i64) -> bool {
    matches!((observed_through, newest_fix), (Some(end), Some(fix)) if fix - end >= after)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Freshness {
    /// The stored decode saw everything the inputs hold.
    Current,
    /// A decode at the current version that saw less than the inputs hold, or
    /// one written before decodes recorded what they saw.
    Stale,
    /// No decode at the current version.
    Missing,
}

/// What a stored decode saw: `inputs_through`, `steps_through`, `observed_through`.
pub type Saw = (Option<i64>, Option<i64>, Option<i64>);

/// The stored decode, `None` without one at the current version, against the
/// inputs' `reach`; and, for a read, against the phone's newest fix (`viewed`,
/// `behind_the_phone`). The decode watch passes none: unread, a day waits for
/// the watch's sync.
pub fn judge(saw: Option<Saw>, reach: Reach, viewed: Option<i64>) -> Freshness {
    match saw {
        None => Freshness::Missing,
        Some((Some(inputs), steps, through))
            if stands(inputs, steps, through, reach) && !behind_the_phone(through, viewed) =>
        {
            Freshness::Current
        }
        Some(_) => Freshness::Stale,
    }
}

/// [`judge`] for one day.
pub async fn freshness(
    pool: &MySqlPool,
    user_id: &str,
    date: &str,
    reach: Reach,
    viewed: Option<i64>,
) -> Result<Freshness> {
    let saw: Option<Saw> = sqlx::query_as(
        "SELECT inputs_through, steps_through, observed_through FROM decoded_days \
         WHERE user_id = ? AND date = ? AND classifier_version = ?",
    )
    .bind(user_id)
    .bind(date)
    .bind(CLASSIFIER_VERSION)
    .fetch_optional(pool)
    .await
    .with_context(|| format!("reading decoded_days.inputs_through for {user_id} {date}"))?;
    Ok(judge(saw, reach, viewed))
}

/// Every stored day, newest first, with what its decode saw (`None`: another
/// version's).
pub async fn stored(pool: &MySqlPool, user_id: &str) -> Result<Vec<(String, Option<Saw>)>> {
    type Row = (String, i32, Option<i64>, Option<i64>, Option<i64>);
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT CAST(date AS CHAR), classifier_version, inputs_through, steps_through, \
         observed_through FROM decoded_days WHERE user_id = ? ORDER BY date DESC",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .context("listing the stored decodes")?;
    Ok(rows
        .into_iter()
        .map(|(date, version, inputs, steps, through)| {
            (
                date,
                (version == CLASSIFIER_VERSION).then_some((inputs, steps, through)),
            )
        })
        .collect())
}

/// Queue the day a read found without a decode that stands, and say whether
/// it was queued. Errors are logged, not returned: the read serves the day
/// either way, and the next read asks again.
pub async fn queue_if_stale(
    pool: &MySqlPool,
    user_id: &str,
    date: &str,
    reach: Reach,
    newest_fix: Option<i64>,
) -> bool {
    match freshness(pool, user_id, date, reach, newest_fix).await {
        Ok(Freshness::Current) => false,
        Ok(_) => {
            crate::fetch_queue::record(pool, QUEUE_KIND, &queue_key(user_id, date)).await;
            true
        }
        Err(e) => {
            eprintln!("decode queue: could not judge {user_id} {date}: {e:#}");
            false
        }
    }
}
