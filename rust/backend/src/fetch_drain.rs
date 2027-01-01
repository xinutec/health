//! The fetch queue's drain, running continuously beside the serving pod.
//!
//! The fold records each lookup it has no data for in `osm_fetch_queue`
//! (`fetch_queue`); this fetches the street names among them from Nominatim, on
//! demand rather than on a daily cron (the user's call): [`watch`] polls every few
//! seconds, so a name is there on the day's next view. The map questions wait for the
//! hourly extract (`extract_drain`), and [`watch`] queues the ground around fixes
//! arriving since its last tick (`motion_log`), so that it is there when the day is read.
//!
//! A sidecar of the `health-auth` pod (kubes `dhall/apps/health.dhall`). Polite:
//! Nominatim one request a second (`nominatim::MIN_INTERVAL`, slept before each), and
//! a failed key retried after a rest that grows with each failure, never in a loop: an
//! attempt is counted and its rest set before it is made, so a crash rests the key too
//! (`fetch_queue::claim`, `retry_wait_s`). `backend fetch-geocodes` calls the same drain.

use std::time::Duration;

use anyhow::{Context, Result};
use sqlx::MySqlPool;

use crate::{fetch_queue, lean, nominatim, osm_mirror};

/// How far back the first tick looks for fixes after a start. A restart happens
/// on every deploy; an hour re-asks the coverage gate for the ground he has
/// just walked, which is memoised and answered from the mirror once covered.
pub const PRECOVER_LOOKBACK_S: i64 = 60 * 60;

/// How far around a new fix (m) the mirror is made ready, so the fold's own
/// 50 m asks for the stay or walk that follows are answered. Far narrower than
/// a box: a highway box covers the next hour of walking too.
pub const PRECOVER_RADIUS_M: f64 = 500.0;

/// Fixes inside one cell this wide are one question: 0.01° is ~1.1 km of
/// latitude, well inside any box the question fetches.
pub const FIX_CELL_DEG: f64 = 0.01;

/// Geocodes per zoom per tick: at one request per second this is the longest a
/// tick spends on names before it looks at the queue again.
pub const GEOCODE_KEYS_PER_TICK: i64 = 200;

/// What one geocode drain did.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct GeocodeDrain {
    pub fetched: usize,
    /// Answered "nothing is here", and cached as such.
    pub empty: usize,
    pub failed: usize,
}

impl GeocodeDrain {
    #[must_use]
    pub fn is_quiet(&self) -> bool {
        *self == Self::default()
    }
}

/// Drain the geocode half of `osm_fetch_queue`.
///
/// ⚠ One request per second is Nominatim's stated policy: exceeding it earns
/// an IP-level ban that takes naming down for everyone behind this address.
///
/// Each attempt is counted before it is made and the key stays visible on
/// failure; deleting it would only have it re-asked forever. `dry_run` lists without fetching.
pub async fn drain_geocodes(
    pool: &MySqlPool,
    client: &reqwest::Client,
    limit: i64,
    dry_run: bool,
) -> Result<GeocodeDrain> {
    let mut out = GeocodeDrain::default();

    // The zooms come from the queue, not a list here: they are declared in
    // `Verified.Geo.BestPlace` and `Verified.Geo.Enrich`, and a drain knowing
    // only remembered zooms would strand a consumer's keys forever.
    let zooms: Vec<i64> = fetch_queue::census(pool)
        .await?
        .into_iter()
        .filter_map(|c| (c.due > 0).then(|| nominatim::zoom_of(&c.kind)).flatten())
        .collect();

    for zoom in zooms {
        let kind = nominatim::query_type(zoom);
        let pending = fetch_queue::due(pool, &kind, limit).await?;
        if pending.is_empty() {
            continue;
        }
        tracing::info!("{kind}: {} key(s) to fetch", pending.len());
        if dry_run {
            continue;
        }
        for p in pending {
            let attempt = fetch_queue::claim(pool, &kind, &p.key).await?;
            // The key is `lat|lon` as rounded by whoever recorded it, parsed not
            // re-rounded, so the answer lands under the key the reader forms.
            let mut parts = p.key.split('|');
            let (Some(lat), Some(lon)) = (
                parts.next().and_then(|v| v.parse::<f64>().ok()),
                parts.next().and_then(|v| v.parse::<f64>().ok()),
            ) else {
                attempt.failed("unparseable key").await?;
                out.failed += 1;
                continue;
            };
            // Before the request, not after. A sleep after the last fetch of a
            // tick is a second wasted; a sleep skipped before the first fetch of
            // the next tick is a policy breach across two ticks.
            tokio::time::sleep(nominatim::MIN_INTERVAL).await;
            match nominatim::reverse(client, lat, lon, zoom).await {
                Ok(nominatim::Fetched::Answer(answer)) => {
                    if answer.is_none() {
                        out.empty += 1;
                    } else {
                        out.fetched += 1;
                    }
                    // An empty answer is cached. Nominatim knowing of nothing
                    // there is a fact about the world and re-asking it every
                    // tick would spend the budget on settled questions.
                    nominatim::cache_put(pool, zoom, lat, lon, &answer).await?;
                    attempt.done().await?;
                }
                Ok(nominatim::Fetched::Refused(status)) => {
                    out.failed += 1;
                    attempt.failed(&format!("HTTP {status}")).await?;
                }
                Err(e) => {
                    out.failed += 1;
                    attempt.failed(&e.to_string()).await?;
                }
            }
        }
    }
    Ok(out)
}

/// A fix the proxy recorded: `(recorded_at` as Unix seconds`, lat, lon)`.
pub type Fix = (i64, f64, f64);

/// One representative per [`FIX_CELL_DEG`] cell, in first-seen order.
///
/// Pure, so the test can hand it a day of fixes and count the questions.
#[must_use]
pub fn cells_of(fixes: &[Fix]) -> Vec<(f64, f64)> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for &(_, lat, lon) in fixes {
        let cell = (
            (lat / FIX_CELL_DEG).floor() as i64,
            (lon / FIX_CELL_DEG).floor() as i64,
        );
        if seen.insert(cell) {
            out.push((lat, lon));
        }
    }
    out
}

/// Fixes the proxy recorded after `since_s`, oldest first, by `recorded_at`:
/// OwnTracks posts a buffered batch with original timestamps, which a cursor on
/// `ts` would skip.
pub async fn fixes_since(pool: &MySqlPool, since_s: i64) -> Result<Vec<Fix>> {
    use sqlx::Row;
    let rows = sqlx::query(
        "SELECT CAST(UNIX_TIMESTAMP(recorded_at) AS SIGNED) AS at_s, lat, lon \
         FROM motion_log WHERE recorded_at > FROM_UNIXTIME(?) ORDER BY recorded_at",
    )
    .bind(since_s)
    .fetch_all(pool)
    .await
    .context("reading motion_log")?;
    rows.iter()
        .map(|r| {
            Ok((
                r.try_get::<i64, _>("at_s")?,
                r.try_get::<f64, _>("lat")?,
                r.try_get::<f64, _>("lon")?,
            ))
        })
        .collect()
}

/// Queue the ground around every fix after `since_s` for every bucket the
/// coverage gate lacks, returning `(newest recorded_at, questions queued)`. Same
/// queue and key vocabulary as the fold's declines, so the extract answers both in one
/// place ([`crate::extract_drain`]). A fix in the same second after the read is missed
/// by the strict `>`; the fold's decline catches it.
pub async fn precover(
    pool: &MySqlPool,
    venue_tags: &[(String, Vec<String>)],
    since_s: i64,
) -> Result<(i64, usize)> {
    let fixes = fixes_since(pool, since_s).await?;
    let Some(&(newest, _, _)) = fixes.last() else {
        return Ok((since_s, 0));
    };
    let now_ms = chrono::Utc::now().timestamp_millis();
    let cells = cells_of(&fixes);
    let vocab = osm_mirror::venue_vocab(venue_tags);
    let mut queued = 0usize;
    for bucket in osm_mirror::BUCKETS {
        let boxes =
            osm_mirror::coverage_rows(pool, bucket, osm_mirror::vocab_for(bucket, &vocab)).await?;
        let kind = osm_mirror::queue_kind(bucket);
        for &(lat, lon) in &cells {
            if lean::osm_covered(lat, lon, PRECOVER_RADIUS_M, &boxes, now_ms, false)? {
                continue;
            }
            let key = osm_mirror::queue_key(lat, lon, PRECOVER_RADIUS_M);
            fetch_queue::record(pool, &kind, &key).await;
            queued += 1;
        }
    }
    Ok((newest.max(since_s), queued))
}

/// Run the drain until SIGTERM: every `interval`, the ground around new
/// fixes, then Nominatim. A failed tick is logged and the next runs (the queue
/// holds the work). Quiet when idle, so a failure line is not skimmed past.
pub async fn watch(pool: &MySqlPool, client: &reqwest::Client, interval: Duration) -> Result<()> {
    let venue_tags = lean::venue_tags()?;
    let mut since_s = chrono::Utc::now().timestamp() - PRECOVER_LOOKBACK_S;
    let mut ticker = tokio::time::interval(interval);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .context("installing the SIGTERM handler")?;
    tracing::info!(
        "fetch-queue watch: every {}s, {}m around new fixes",
        interval.as_secs(),
        PRECOVER_RADIUS_M,
    );
    loop {
        tokio::select! {
            _ = term.recv() => {
                tracing::info!("fetch-queue watch: shutting down");
                return Ok(());
            }
            _ = ticker.tick() => {}
        }
        match precover(pool, &venue_tags, since_s).await {
            Ok((newest, queued)) => {
                since_s = newest;
                if queued > 0 {
                    tracing::info!("precover: {queued} question(s) queued around new fixes");
                }
            }
            Err(e) => tracing::error!(error = %format!("{e:#}"), "precover failed"),
        }
        match drain_geocodes(pool, client, GEOCODE_KEYS_PER_TICK, false).await {
            Ok(d) if d.is_quiet() => {}
            Ok(d) => tracing::info!(
                "geocodes: fetched {} · {} empty (cached as such) · {} failed",
                d.fetched,
                d.empty,
                d.failed
            ),
            Err(e) => tracing::error!(error = %format!("{e:#}"), "geocode drain failed"),
        }
    }
}
