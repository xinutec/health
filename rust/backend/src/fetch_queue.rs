//! What the serving path could not answer, so the drain beside it can fetch it.
//!
//! The fold declines a lookup it has no data for ("nothing is there" would be a
//! claim), and without a record the same coordinate went unanswered on every
//! fold. Fetching inline would put a network round trip on the serving path, so
//! the request records it: a street name is fetched within seconds
//! (`crate::fetch_drain`), a map question by the hourly extract
//! (`crate::extract_drain`).
//!
//! `kind` is `osm_cache.query_type`, so the drain writes into the cache the
//! fold reads.
//!
//! Recording is best effort: [`record`] logs and returns `Ok` on a write
//! failure rather than fail a page; the next fold records the miss again.
//!
//! Every decline comes through `MirrorSource`'s coverage gate, the one writer.
//! The names' drain runs in the `health-fetch` sidecar, or by hand as
//! `backend fetch-geocodes`.

use anyhow::{Context, Result};
use sqlx::{MySqlPool, Row};

/// The queue `kind` for a feature bucket, namespaced apart from the geocode's
/// `nominatim_z<n>` kinds.
#[must_use]
pub fn queue_kind(bucket: &str) -> String {
    format!("osm_{bucket}")
}

/// The queue key for one declined question, not a box: grid-snapped boxes leave
/// points near a cell edge uncovered, since `osm_covered` wants the disc inside
/// one box. The key stays exact, `asked_count` counts folds that wanted it, and
/// the drain dedups against the coverage gate. Full precision, as
/// `rowset_answerer::decline_key`.
#[must_use]
pub fn queue_key(lat: f64, lon: f64, radius_m: f64) -> String {
    format!("{lat}|{lon}|{radius_m}")
}

/// Read a key back. `None` when it is not three numbers.
#[must_use]
pub fn parse_queue_key(key: &str) -> Option<(f64, f64, f64)> {
    let mut p = key.split('|');
    let lat = p.next()?.parse().ok()?;
    let lon = p.next()?.parse().ok()?;
    let radius = p.next()?.parse().ok()?;
    if p.next().is_some() {
        return None;
    }
    Some((lat, lon, radius))
}

/// The wait after a first failed attempt, in seconds; each later failure waits
/// [`RETRY_FACTOR`] times longer, up to [`RETRY_CAP_S`]. A count of quick
/// retries ran out inside one outage and retired every key asked in
/// it; a wait outlasts the outage, and a key that never succeeds costs one
/// request a day and stays visible with its count and error.
pub const RETRY_BASE_S: i64 = 60;
pub const RETRY_FACTOR: i64 = 4;
pub const RETRY_CAP_S: i64 = 86_400;

/// How long a key rests after an attempt, given the attempts before it.
#[must_use]
pub fn retry_wait_s(attempts_before: i32) -> i64 {
    let mut wait = RETRY_BASE_S;
    for _ in 0..attempts_before.max(0) {
        wait = wait.saturating_mul(RETRY_FACTOR);
        if wait >= RETRY_CAP_S {
            return RETRY_CAP_S;
        }
    }
    wait
}

/// One thing to fetch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pending {
    pub kind: String,
    pub key: String,
    /// How many folds have wanted it. A high count is a coordinate he visits.
    pub asked_count: i32,
    pub attempts: i32,
    /// A refresh of an expired box, as against a lookup with no answer at all.
    pub refresh: bool,
}

/// Note that a lookup went unanswered. Idempotent per `(kind, key)`.
///
/// Errors are logged, not returned — see the module header.
pub async fn record(pool: &MySqlPool, kind: &str, key: &str) {
    record_as(pool, kind, key, false).await;
}

/// Note that a lookup was answered from an expired box, which is due a fetch.
/// It waits behind every unanswered lookup ([`due`]): re-decoding old days
/// asks for hundreds of these, and none of them is a blank on a page.
pub async fn record_refresh(pool: &MySqlPool, kind: &str, key: &str) {
    record_as(pool, kind, key, true).await;
}

/// Rows one batched note writes at once.
const RECORD_BATCH: usize = 500;

/// [`record`] and [`record_refresh`] for many keys in few statements, as
/// `(kind, key, refresh)`: one commit each, where a fold's hundreds of notes
/// were a commit apiece (about 60 ms each in production). Errors are logged,
/// as [`record`]'s are.
pub async fn record_all(pool: &MySqlPool, notes: &[(String, String, bool)]) {
    for batch in notes.chunks(RECORD_BATCH) {
        let mut qb = sqlx::QueryBuilder::<sqlx::MySql>::new(
            "INSERT INTO osm_fetch_queue (kind, fetch_key, refresh) ",
        );
        qb.push_values(batch, |mut row, (kind, key, refresh)| {
            row.push_bind(kind).push_bind(key).push_bind(*refresh);
        });
        qb.push(" ON DUPLICATE KEY UPDATE asked_count = asked_count + 1");
        if let Err(e) = qb.build().execute(pool).await {
            // Loud, and not fatal, as in `record_as`.
            eprintln!(
                "osm_fetch_queue: could not record {} note(s): {e}",
                batch.len()
            );
        }
    }
}

/// Drop every key of `kind` but `keep`, for a kind whose whole question is
/// set at once (the route tiles a refresh run finds due). Returns how many.
pub async fn forget_except(pool: &MySqlPool, kind: &str, keep: &[String]) -> Result<u64> {
    let mut qb =
        sqlx::QueryBuilder::<sqlx::MySql>::new("DELETE FROM osm_fetch_queue WHERE kind = ");
    qb.push_bind(kind);
    if !keep.is_empty() {
        qb.push(" AND fetch_key NOT IN (");
        let mut keys = qb.separated(", ");
        for k in keep {
            keys.push_bind(k);
        }
        keys.push_unseparated(")");
    }
    Ok(qb
        .build()
        .execute(pool)
        .await
        .with_context(|| format!("dropping {kind} keys no longer asked for"))?
        .rows_affected())
}

async fn record_as(pool: &MySqlPool, kind: &str, key: &str, refresh: bool) {
    let out = sqlx::query(
        "INSERT INTO osm_fetch_queue (kind, fetch_key, refresh) VALUES (?, ?, ?) \
         ON DUPLICATE KEY UPDATE asked_count = asked_count + 1",
    )
    .bind(kind)
    .bind(key)
    .bind(refresh)
    .execute(pool)
    .await;
    if let Err(e) = out {
        // Loud, and not fatal. dev-lint: this is not a masking fallback —
        // the value is a side record, the caller has no use for the error, and
        // the miss re-records on the next fold.
        eprintln!("osm_fetch_queue: could not record {kind}({key}): {e}");
    }
}

/// Keys whose wait is over, capped: unanswered lookups before refreshes of
/// expired boxes, then never-failed first, so a key that keeps
/// failing cannot hold a new one back, then most-wanted (`asked_count` DESC),
/// so the rate-limited budget goes to coordinates several days want. `retry_at`
/// is when a key is next tried; NULL is retired, which no comparison matches.
pub async fn due(pool: &MySqlPool, kind: &str, limit: i64) -> Result<Vec<Pending>> {
    let rows = sqlx::query(
        "SELECT kind, fetch_key, asked_count, attempts, refresh FROM osm_fetch_queue \
         WHERE kind = ? AND retry_at <= NOW() \
         ORDER BY refresh ASC, attempts ASC, asked_count DESC, first_seen ASC LIMIT ?",
    )
    .bind(kind)
    .bind(limit)
    .fetch_all(pool)
    .await
    .context("reading osm_fetch_queue")?;
    rows.into_iter()
        .map(|r| {
            Ok(Pending {
                kind: r.try_get("kind")?,
                key: r.try_get("fetch_key")?,
                asked_count: r.try_get("asked_count")?,
                attempts: r.try_get("attempts")?,
                refresh: r.try_get("refresh")?,
            })
        })
        .collect()
}

/// Keys of `kind` not to be tried now: resting after a failure, or retired.
pub async fn resting(pool: &MySqlPool, kind: &str) -> Result<std::collections::HashSet<String>> {
    let keys: Vec<String> = sqlx::query_scalar(
        "SELECT fetch_key FROM osm_fetch_queue \
         WHERE kind = ? AND (retry_at IS NULL OR retry_at > NOW())",
    )
    .bind(kind)
    .fetch_all(pool)
    .await
    .context("reading the resting osm_fetch_queue keys")?;
    Ok(keys.into_iter().collect())
}

/// One counted attempt at a key. Counting after the fetch, a crash mid-fetch (an
/// OOM kill) counted nothing and every restart asked the same key first,
/// forever; an outcome is written only through this, so it is always counted.
#[must_use = "record the outcome with done, failed or retire"]
pub struct Attempt<'a> {
    pool: &'a MySqlPool,
    kind: &'a str,
    key: &'a str,
}

/// Count an attempt at `key` before making it, and set its rest
/// ([`retry_wait_s`]) now, so a crash mid-fetch rests the key as a failure does.
pub async fn claim<'a>(pool: &'a MySqlPool, kind: &'a str, key: &'a str) -> Result<Attempt<'a>> {
    let before: Option<i32> =
        sqlx::query_scalar("SELECT attempts FROM osm_fetch_queue WHERE kind = ? AND fetch_key = ?")
            .bind(kind)
            .bind(key)
            .fetch_optional(pool)
            .await
            .context("reading an osm_fetch_queue row's attempts")?;
    sqlx::query(
        "UPDATE osm_fetch_queue SET attempts = attempts + 1, \
         retry_at = TIMESTAMPADD(SECOND, ?, NOW()), \
         last_error = 'attempt started; no outcome recorded' \
         WHERE kind = ? AND fetch_key = ?",
    )
    .bind(retry_wait_s(before.unwrap_or(0)))
    .bind(kind)
    .bind(key)
    .execute(pool)
    .await
    .context("claiming an osm_fetch_queue row")?;
    Ok(Attempt { pool, kind, key })
}

impl<'a> Attempt<'a> {
    /// An outcome for a key with no attempt of its own to count: one a stored
    /// box already answers, or one answered from an extract
    /// (`extract_drain`), which asks no server.
    #[must_use = "record the outcome with done, failed or retire"]
    pub fn resumed(pool: &'a MySqlPool, kind: &'a str, key: &'a str) -> Self {
        Attempt { pool, kind, key }
    }
}

impl Attempt<'_> {
    /// The key is answered: drop it.
    pub async fn done(self) -> Result<()> {
        sqlx::query("DELETE FROM osm_fetch_queue WHERE kind = ? AND fetch_key = ?")
            .bind(self.kind)
            .bind(self.key)
            .execute(self.pool)
            .await
            .context("clearing an osm_fetch_queue row")?;
        Ok(())
    }

    /// The attempt failed; the key stays visible and is retried after the
    /// rest `claim` set.
    pub async fn failed(self, why: &str) -> Result<()> {
        self.note(false, why).await
    }

    /// The key will fail the same way every time (a malformed query, an area
    /// the endpoint will not serve): no further attempts, the row carries why.
    /// The row stays rather than being deleted: a deleted key reappears on the
    /// next fold, an invisible retry loop.
    pub async fn retire(self, why: &str) -> Result<()> {
        self.note(true, why).await
    }

    /// A clean shutdown interrupted it: not an attempt. Every deploy stops the
    /// drains, and counting that would retire whichever key was in flight.
    pub async fn release(self) -> Result<()> {
        sqlx::query(
            "UPDATE osm_fetch_queue SET attempts = GREATEST(attempts - 1, 0), \
             retry_at = NOW(), last_error = 'interrupted by a shutdown' \
             WHERE kind = ? AND fetch_key = ?",
        )
        .bind(self.kind)
        .bind(self.key)
        .execute(self.pool)
        .await
        .context("releasing an osm_fetch_queue row")?;
        Ok(())
    }

    async fn note(self, retire: bool, why: &str) -> Result<()> {
        // Truncated here: MariaDB truncates silently or errors depending on
        // strict mode.
        let why: String = why.chars().take(255).collect();
        sqlx::query(
            "UPDATE osm_fetch_queue SET retry_at = IF(?, NULL, retry_at), last_error = ? \
             WHERE kind = ? AND fetch_key = ?",
        )
        .bind(retire)
        .bind(&why)
        .bind(self.kind)
        .bind(self.key)
        .execute(self.pool)
        .await
        .context("recording an osm_fetch_queue outcome")?;
        Ok(())
    }
}

/// One kind's rows: `due` now, `resting` after a failure, `retired` for good.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Census {
    pub kind: String,
    pub due: i64,
    pub resting: i64,
    pub retired: i64,
}

/// What is in the queue, by kind.
pub async fn census(pool: &MySqlPool) -> Result<Vec<Census>> {
    // `CAST(… AS SIGNED)`: MariaDB sums a boolean into DECIMAL, which sqlx will
    // not hand back as an i64 — a mismatch that only shows up on real rows.
    let rows = sqlx::query(
        "SELECT kind, \
            CAST(SUM(retry_at <= NOW()) AS SIGNED) AS due, \
            CAST(SUM(retry_at > NOW()) AS SIGNED) AS resting, \
            CAST(SUM(retry_at IS NULL) AS SIGNED) AS retired \
         FROM osm_fetch_queue GROUP BY kind ORDER BY kind",
    )
    .fetch_all(pool)
    .await
    .context("censusing osm_fetch_queue")?;
    rows.into_iter()
        .map(|r| {
            // A SUM over NULL comparisons is NULL when every row is retired.
            let n =
                |name: &str| -> Result<i64> { Ok(r.try_get::<Option<i64>, _>(name)?.unwrap_or(0)) };
            Ok(Census {
                kind: r.try_get("kind")?,
                due: n("due")?,
                resting: n("resting")?,
                retired: n("retired")?,
            })
        })
        .collect()
}
