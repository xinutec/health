//! Telling the owner that the phone sends no position any more: only they can start
//! OwnTracks again, and the record has a hole until they do.
//!
//! When a phone counts as silent and what is said of it is `Verified.Owntracks.wordFor`.
//! What was told is kept only once ntfy has taken it, so a message that could not go is
//! tried again at the next run.

use anyhow::{Context, Result};
use chrono::DateTime;
use chrono_tz::Tz;
use sqlx::MySqlPool;

use crate::lean::{self, PhoneWord};
use crate::ntfy::{Message, Ntfy};
use crate::{classification_inputs, sync_state, timezone, tz_lookup};

/// The silence last told of: the time of the fix before it.
const TOLD: &str = "phone_silence_told";
/// The message's name at ntfy. One for all silences, so that there is one at most.
const ID: &str = "phone-silence";

/// Say that the phone has gone silent, or take that back.
pub async fn tell(pool: &MySqlPool, ntfy: &Ntfy<'_>, page: &str, now: i64) -> Result<()> {
    let user = &ntfy.cfg.user;
    let Some(fix) = classification_inputs::newest_fix(pool, user).await? else {
        return Ok(());
    };
    let told = sync_state::get(pool, user, TOLD)
        .await?
        .map(|v| {
            v.parse()
                .with_context(|| format!("{TOLD} is no time: {v:?}"))
        })
        .transpose()?;
    // The clock where the phone was last.
    let zone = tz_lookup::shared().zone(fix.lat, fix.lon);
    let hour = zone
        .as_deref()
        .and_then(|z| timezone::local_hour_of(now, z).ok());
    match lean::phone_word(fix.ts, now, hour, told)? {
        PhoneWord::Silent { since, quiet } => {
            let m = message(since, now, zone.as_deref(), quiet, page)?;
            ntfy.send(&m).await?;
            sync_state::set_with(pool, user, TOLD, &since.to_string()).await?;
            tracing::info!("[{user}] the phone is silent: {}", m.title);
        }
        PhoneWord::TakeBack => {
            ntfy.take_back(ID).await?;
            sync_state::forget(pool, user, TOLD).await?;
            tracing::info!("[{user}] the phone sends again");
        }
        PhoneWord::Nothing => {}
    }
    Ok(())
}

/// The message about a phone silent since `since`, written as the day's page writes it: the
/// day too where it is not today's. Without a zone the clock is UTC, and says so.
pub fn message(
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
        id: ID,
        title: format!("No position since {clock}{utc}"),
        text: "Is OwnTracks running on your phone?".to_string(),
        quiet,
        click: page.to_string(),
    })
}
