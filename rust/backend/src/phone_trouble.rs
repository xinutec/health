//! Telling the owner of a trouble with their phone that only they can mend: it sends no
//! position any more, or its GPS is dead. Until they do, the record has a hole, or coarse
//! tracks.
//!
//! When each counts as one and what is said of it is `Verified.Owntracks` (`silenceWord`,
//! `gpsWord`). What was told is kept only once ntfy has taken it, so a message that could not
//! go is tried again at the next run.

use anyhow::{Context, Result};
use chrono::DateTime;
use chrono_tz::Tz;
use sqlx::MySqlPool;

use crate::lean::{self, LastSpeed, PhoneWord};
use crate::ntfy::{Message, Ntfy};
use crate::{classification_inputs, sync_state, timezone, tz_lookup};

struct Trouble {
    /// Its message's name at ntfy. One for all of its kind, so that there is one at most.
    id: &'static str,
    /// The key of the one last told of (`sync_state`): the last sign before it that all was
    /// well.
    told: &'static str,
}

const SILENCE: Trouble = Trouble {
    id: "phone-silence",
    told: "phone_silence_told",
};
const NO_GPS: Trouble = Trouble {
    id: "phone-gps",
    told: "phone_gps_told",
};

/// Say what is wrong with the phone, or take it back.
pub async fn tell(pool: &MySqlPool, ntfy: &Ntfy<'_>, page: &str, now: i64) -> Result<()> {
    let user = &ntfy.cfg.user;
    let Some(fix) = classification_inputs::newest_fix(pool, user).await? else {
        return Ok(());
    };
    // The clock where the phone was last.
    let zone = tz_lookup::shared().zone(fix.lat, fix.lon);
    let hour = zone
        .as_deref()
        .and_then(|z| timezone::local_hour_of(now, z).ok());

    let silence = async {
        let word =
            lean::phone_silence_word(fix.ts, now, hour, SILENCE.last_told(pool, user).await?)?;
        let message = |since, quiet| silence_message(since, now, zone.as_deref(), quiet, page);
        SILENCE.say(pool, ntfy, word, message).await
    };
    let gps = async {
        let Some(speed) = last_speed(pool, user).await? else {
            return Ok(());
        };
        let word = lean::phone_gps_word(speed, hour, NO_GPS.last_told(pool, user).await?)?;
        let message = |_, quiet| Ok(no_gps_message(speed.walks, quiet, page));
        NO_GPS.say(pool, ntfy, word, message).await
    };
    // One that fails does not keep the other from being told.
    let failed: Vec<String> = [silence.await, gps.await]
        .into_iter()
        .filter_map(|r: Result<()>| r.err().map(|e| format!("{e:#}")))
        .collect();
    anyhow::ensure!(failed.is_empty(), "{}", failed.join("; "));
    Ok(())
}

impl Trouble {
    async fn last_told(&self, pool: &MySqlPool, user: &str) -> Result<Option<i64>> {
        sync_state::get(pool, user, self.told)
            .await?
            .map(|v| {
                v.parse()
                    .with_context(|| format!("{} is no time: {v:?}", self.told))
            })
            .transpose()
    }

    async fn say(
        &self,
        pool: &MySqlPool,
        ntfy: &Ntfy<'_>,
        word: PhoneWord,
        message: impl FnOnce(i64, bool) -> Result<Message>,
    ) -> Result<()> {
        let user = &ntfy.cfg.user;
        match word {
            PhoneWord::Tell { since, quiet } => {
                let m = message(since, quiet)?;
                ntfy.send(&m).await?;
                sync_state::set_with(pool, user, self.told, &since.to_string()).await?;
                tracing::info!("[{user}] {}: told, {}", self.id, m.title);
            }
            PhoneWord::TakeBack => {
                ntfy.take_back(self.id).await?;
                sync_state::forget(pool, user, self.told).await?;
                tracing::info!("[{user}] {}: over", self.id);
            }
            PhoneWord::Nothing => {}
        }
        Ok(())
    }
}

/// A walk long enough to show whether its fixes carry a speed.
const WALK_MIN_S: i64 = 300;
const WALK_MIN_FIXES: i64 = 5;

/// The last fix that carried a speed, and the walks since. A position by Wi-Fi or cell has
/// none, and goes on coming when the GPS is dead.
pub async fn last_speed(pool: &MySqlPool, user_id: &str) -> Result<Option<LastSpeed>> {
    let last: Option<u32> = sqlx::query_scalar(
        "SELECT ts FROM motion_log WHERE user_id = ? AND vel IS NOT NULL ORDER BY ts DESC LIMIT 1",
    )
    .bind(user_id)
    .fetch_optional(pool)
    .await
    .with_context(|| format!("reading the last speed of {user_id}'s phone"))?;
    let Some(last) = last else { return Ok(None) };
    // The inner count names the user and `last` again: without them it reads all the fixes
    // there are, for every walk.
    let walks: u64 = sqlx::query_scalar(
        "SELECT CAST(COUNT(*) AS UNSIGNED) \
         FROM decoded_days d, JSON_TABLE(d.segments_json, '$[*]' COLUMNS ( \
             mode VARCHAR(16) PATH '$.mode', \
             s BIGINT PATH '$.startTs', \
             e BIGINT PATH '$.endTs')) w \
         WHERE d.user_id = ? AND d.date >= DATE(FROM_UNIXTIME(? - 86400)) AND w.mode = 'walking' \
           AND w.s > ? AND w.e - w.s >= ? \
           AND (SELECT COUNT(*) FROM motion_log m \
                WHERE m.user_id = ? AND m.ts > ? AND m.ts BETWEEN w.s AND w.e) >= ?",
    )
    .bind(user_id)
    .bind(last)
    .bind(last)
    .bind(WALK_MIN_S)
    .bind(user_id)
    .bind(last)
    .bind(WALK_MIN_FIXES)
    .fetch_one(pool)
    .await
    .with_context(|| format!("counting {user_id}'s walks since the last speed"))?;
    Ok(Some(LastSpeed {
        ts: i64::from(last),
        walks,
    }))
}

/// The message about a phone silent since `since`, written as the day's page writes it: the
/// day too where it is not today's. Without a zone the clock is UTC, and says so.
pub fn silence_message(
    since: i64,
    now: i64,
    zone: Option<&str>,
    quiet: bool,
    page: &str,
) -> Result<Message> {
    let tz: Option<Tz> = zone.and_then(|z| z.parse().ok());
    let local = |t: i64| {
        DateTime::from_timestamp(t, 0)
            .map(|t| t.with_timezone(&tz.unwrap_or(Tz::UTC)))
            .with_context(|| format!("{t} is not a representable instant"))
    };
    let (at, today) = (local(since)?, local(now)?.date_naive());
    let clock = if at.date_naive() == today {
        at.format("%H:%M")
    } else {
        at.format("%-d %b, %H:%M")
    };
    let utc = if tz.is_some() { "" } else { " UTC" };
    Ok(Message {
        id: SILENCE.id,
        title: format!("No position since {clock}{utc}"),
        text: "Is OwnTracks running on your phone?".to_string(),
        quiet,
        click: page.to_string(),
    })
}

/// The message about a dead GPS. What its title says is so whatever the cause.
pub fn no_gps_message(walks: u64, quiet: bool, page: &str) -> Message {
    Message {
        id: NO_GPS.id,
        title: format!("No GPS on your last {walks} walks"),
        text: "Your positions come from Wi-Fi and cell only. Restarting the phone may help."
            .to_string(),
        quiet,
        click: page.to_string(),
    }
}
