//! Map questions asked of Overpass by the owner's devices instead of the
//! server.
//!
//! Overpass refuses the server's address (isis, since 2026-12-06) while it
//! answers a phone. So an open app leases one queued question ([`lease`]),
//! sends the query to Overpass itself, and posts the gzipped answer back
//! ([`answer`]); the fetch sidecar reads it into the mirror ([`ingest`]) by the
//! same path its own fetches take, or, for a bus or rail tile, into the route
//! mirrors (`route_mirror`). The serving process only stores bytes: an
//! answer is up to tens of megabytes of JSON, and the server's memory limit is
//! why the sidecar exists.
//!
//! The lease is the queue's own attempt (`fetch_queue::claim`): counted before
//! the device asks, so a device that never comes back leaves the key resting
//! as a failure does, and no second device is handed it meanwhile.

use std::io::Read;

use anyhow::{Context, Result};
use serde::Serialize;
use sqlx::{MySqlPool, Row};

use crate::{fetch_queue, lean, osm_mirror, overpass, route_mirror};

/// How long a device has to answer, seconds. An Overpass query is given 25 s
/// to run and may wait minutes for a slot when the service is at capacity.
pub const LEASE_S: i64 = 300;

/// The largest gzipped answer accepted. A dense city box is ~53 MB of JSON,
/// which gzips to a few.
pub const MAX_ANSWER_BYTES: usize = 32 * 1024 * 1024;

/// The largest unpacked answer read. Past it the answer is refused rather than
/// held in the sidecar's memory.
pub const MAX_UNPACKED_BYTES: u64 = 256 * 1024 * 1024;

/// A relay lease's id: its own type, so it cannot be passed where another
/// number is meant. A plain number in SQL, URLs and JSON.
#[derive(Debug, Clone, Copy, PartialEq, Eq, sqlx::Type, Serialize, serde::Deserialize)]
#[sqlx(transparent)]
pub struct LeaseId(pub u64);

/// One question handed to a device.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Lease {
    pub id: LeaseId,
    /// The Overpass QL to send, as `data=` of a form POST.
    pub query: String,
    /// Where to send it, in order.
    pub urls: Vec<String>,
    /// Seconds the device has before the question goes back to the queue.
    pub expires_in_s: i64,
}

/// What is left of the map queue, for the page that fetches it.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Progress {
    /// Map questions due now.
    pub due: i64,
    /// Map questions resting after a failed attempt, due again later.
    pub resting: i64,
}

/// Whether a queue kind is a map question: a mirror box or a route tile, not a
/// geocode.
fn is_map_kind(kind: &str) -> bool {
    osm_mirror::bucket_of(kind).is_some() || route_mirror::mode_of(kind).is_some()
}

/// The map queue's size.
pub async fn progress(pool: &MySqlPool) -> Result<Progress> {
    let mut p = Progress { due: 0, resting: 0 };
    for c in fetch_queue::census(pool).await? {
        if is_map_kind(&c.kind) {
            p.due += c.due;
            p.resting += c.resting;
        }
    }
    Ok(p)
}

/// Lease the next due map question, or `None` when nothing is due. Route tiles
/// go first: a few dozen a week against tens of thousands of boxes, and a
/// tile left stale fails its daily job. A box the mirror already covers is
/// cleared on the way, as the drain clears it.
pub async fn lease(
    pool: &MySqlPool,
    venue_tags: &[(String, Vec<String>)],
) -> Result<Option<Lease>> {
    let census = fetch_queue::census(pool).await?;
    for c in &census {
        let Some(mode) = route_mirror::mode_of(&c.kind) else {
            continue;
        };
        if c.due == 0 {
            continue;
        }
        for p in fetch_queue::due(pool, &c.kind, 8).await? {
            let attempt = fetch_queue::claim(pool, &c.kind, &p.key).await?;
            let Some(tile) = route_mirror::parse_queue_key(&p.key) else {
                attempt.retire("unparseable tile key").await?;
                continue;
            };
            let query = lean::overpass_query(mode, &tile)?;
            let bbox = osm_mirror::Bbox {
                min_lat: tile.min_lat,
                max_lat: tile.max_lat,
                min_lon: tile.min_lon,
                max_lon: tile.max_lon,
            };
            let _ = attempt;
            return Ok(Some(
                record_lease(pool, &c.kind, &p.key, &bbox, query).await?,
            ));
        }
    }
    let vocab = osm_mirror::venue_vocab(venue_tags);
    for c in &census {
        let Some(bucket) = osm_mirror::bucket_of(&c.kind) else {
            continue;
        };
        if c.due == 0 {
            continue;
        }
        let bucket_vocab = osm_mirror::vocab_for(bucket, &vocab);
        let boxes = osm_mirror::coverage_rows(pool, bucket, bucket_vocab).await?;
        for p in fetch_queue::due(pool, &c.kind, 8).await? {
            let attempt = fetch_queue::claim(pool, &c.kind, &p.key).await?;
            let Some((lat, lon, radius_m)) = osm_mirror::parse_queue_key(&p.key) else {
                attempt.retire("unparseable key").await?;
                continue;
            };
            let now_ms = chrono::Utc::now().timestamp_millis();
            if lean::osm_covered(lat, lon, radius_m, &boxes, now_ms, false)? {
                attempt.done().await?;
                continue;
            }
            let half_width_m = match osm_mirror::half_width_for(bucket, radius_m) {
                Ok(w) => w,
                Err(e) => {
                    attempt.retire(&e.to_string()).await?;
                    continue;
                }
            };
            let bbox = osm_mirror::fetch_bbox_around(lat, lon, half_width_m);
            let query = osm_mirror::overpass_query(bucket, &bbox, venue_tags)?;
            // The claim stands as the attempt; its outcome comes with the answer.
            let _ = attempt;
            return Ok(Some(
                record_lease(pool, &c.kind, &p.key, &bbox, query).await?,
            ));
        }
    }
    Ok(None)
}

/// Hand a claimed key to a device: the lease row the answer comes back to.
async fn record_lease(
    pool: &MySqlPool,
    kind: &str,
    key: &str,
    bbox: &osm_mirror::Bbox,
    query: String,
) -> Result<Lease> {
    let id = sqlx::query(
        "INSERT INTO osm_fetch_relay \
         (kind, fetch_key, min_lat, max_lat, min_lon, max_lon, expires_at) \
         VALUES (?, ?, ?, ?, ?, ?, TIMESTAMPADD(SECOND, ?, NOW()))",
    )
    .bind(kind)
    .bind(key)
    .bind(bbox.min_lat)
    .bind(bbox.max_lat)
    .bind(bbox.min_lon)
    .bind(bbox.max_lon)
    .bind(LEASE_S)
    .execute(pool)
    .await
    .context("recording a relay lease")?
    .last_insert_id();
    Ok(Lease {
        id: LeaseId(id),
        query,
        urls: overpass::attempt_urls(0)
            .iter()
            .map(|u| (*u).to_string())
            .collect(),
        expires_in_s: LEASE_S,
    })
}

/// Whether an answer was taken.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Taken {
    Stored,
    /// No open lease by that id: answered already, expired, or never handed out.
    NoLease,
    /// Overpass refused the device (a ban is a 200 with only an `error`): the
    /// key rests as after a failure, and the device should back off.
    Refused(String),
}

/// Answers up to this size, gzipped, are unpacked and read on arrival: a
/// refusal is a few hundred bytes, and an area's data is far more.
pub const PEEK_GZ_BYTES: usize = 64 * 1024;

/// Store a device's gzipped answer for the sidecar, or turn a refusal into a
/// failure there and then.
pub async fn answer(pool: &MySqlPool, id: LeaseId, gzipped: &[u8]) -> Result<Taken> {
    if gzipped.len() <= PEEK_GZ_BYTES
        && let Some(why) = unpack(gzipped).ok().as_deref().and_then(overpass::refusal)
    {
        return Ok(match failed(pool, id, &why).await? {
            Taken::Stored => Taken::Refused(why),
            other => other,
        });
    }
    let n = sqlx::query(
        "UPDATE osm_fetch_relay SET answer = ?, answered_at = NOW() \
         WHERE id = ? AND answered_at IS NULL AND expires_at > NOW()",
    )
    .bind(gzipped)
    .bind(id)
    .execute(pool)
    .await
    .context("storing a relayed answer")?
    .rows_affected();
    Ok(if n == 1 {
        Taken::Stored
    } else {
        Taken::NoLease
    })
}

/// A device could not get an answer: the key rests as after any failed fetch.
/// Never retired from here: a device's report is not a permanent verdict.
pub async fn failed(pool: &MySqlPool, id: LeaseId, why: &str) -> Result<Taken> {
    let Some((kind, key)) = take(pool, id, true).await? else {
        return Ok(Taken::NoLease);
    };
    fetch_queue::Attempt::resumed(pool, &kind, &key)
        .failed(&format!("relayed: {why}"))
        .await?;
    Ok(Taken::Stored)
}

/// Remove an open lease, returning its key. `open_only`: only a lease not yet
/// answered.
async fn take(pool: &MySqlPool, id: LeaseId, open_only: bool) -> Result<Option<(String, String)>> {
    let row = sqlx::query(
        "SELECT kind, fetch_key FROM osm_fetch_relay \
         WHERE id = ? AND (answered_at IS NULL OR NOT ?)",
    )
    .bind(id)
    .bind(open_only)
    .fetch_optional(pool)
    .await
    .context("reading a relay lease")?;
    let Some(row) = row else { return Ok(None) };
    sqlx::query("DELETE FROM osm_fetch_relay WHERE id = ?")
        .bind(id)
        .execute(pool)
        .await
        .context("removing a relay lease")?;
    Ok(Some((row.try_get("kind")?, row.try_get("fetch_key")?)))
}

/// What one [`ingest`] pass did.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Ingested {
    pub fetched: u64,
    pub rows_written: u64,
    /// Answers that did not read or did not answer their box.
    pub failed: u64,
    /// Leases that expired unanswered.
    pub expired: u64,
}

impl Ingested {
    #[must_use]
    pub fn is_quiet(&self) -> bool {
        *self == Self::default()
    }
}

/// Read up to `limit` relayed answers into the mirror, and drop the leases
/// that expired unanswered (their keys already rest from the claim).
pub async fn ingest(
    pool: &MySqlPool,
    venue_tags: &[(String, Vec<String>)],
    limit: i64,
) -> Result<Ingested> {
    let expired = sqlx::query(
        "DELETE FROM osm_fetch_relay WHERE answered_at IS NULL AND expires_at <= NOW()",
    )
    .execute(pool)
    .await
    .context("dropping expired relay leases")?
    .rows_affected();
    let mut out = Ingested {
        expired,
        ..Ingested::default()
    };

    let ids: Vec<u64> = sqlx::query_scalar(
        "SELECT id FROM osm_fetch_relay WHERE answered_at IS NOT NULL ORDER BY answered_at LIMIT ?",
    )
    .bind(limit)
    .fetch_all(pool)
    .await
    .context("listing relayed answers")?;
    let vocab = osm_mirror::venue_vocab(venue_tags);

    for id in ids {
        let row = sqlx::query(
            "SELECT kind, fetch_key, min_lat, max_lat, min_lon, max_lon, answer \
             FROM osm_fetch_relay WHERE id = ?",
        )
        .bind(id)
        .fetch_one(pool)
        .await
        .context("reading a relayed answer")?;
        let kind: String = row.try_get("kind")?;
        let key: String = row.try_get("fetch_key")?;
        let bbox = osm_mirror::Bbox {
            min_lat: row.try_get("min_lat")?,
            max_lat: row.try_get("max_lat")?,
            min_lon: row.try_get("min_lon")?,
            max_lon: row.try_get("max_lon")?,
        };
        let gz: Vec<u8> = row.try_get("answer")?;
        drop(row);
        sqlx::query("DELETE FROM osm_fetch_relay WHERE id = ?")
            .bind(id)
            .execute(pool)
            .await
            .context("removing a relayed answer")?;
        let attempt = fetch_queue::Attempt::resumed(pool, &kind, &key);
        let body = match unpack(&gz) {
            Ok(b) => b,
            Err(e) => {
                attempt.failed(&format!("relayed answer: {e:#}")).await?;
                out.failed += 1;
                continue;
            }
        };
        drop(gz);
        if let Some(why) = overpass::refusal(&body) {
            attempt
                .failed(&format!("relayed answer without data: {why}"))
                .await?;
            out.failed += 1;
            continue;
        }
        // A route tile: its relations bring member nodes from anywhere, so
        // there is no box to check them against.
        if let Some(mode) = route_mirror::mode_of(&kind) {
            let tile = lean::MirrorTile {
                min_lat: bbox.min_lat,
                max_lat: bbox.max_lat,
                min_lon: bbox.min_lon,
                max_lon: bbox.max_lon,
            };
            let routes = match lean::extract_routes(mode, &body) {
                Ok(r) => r,
                Err(e) => {
                    attempt.failed(&format!("relayed answer: {e:#}")).await?;
                    out.failed += 1;
                    continue;
                }
            };
            drop(body);
            let written = route_mirror::merge_tile(pool, mode, &tile, &routes).await?;
            attempt.done().await?;
            out.fetched += 1;
            out.rows_written += written;
            tracing::info!(
                "  relayed {mode} tile {} routes={written}",
                lean::tile_key(&tile)
            );
            continue;
        }
        let Some(bucket) = osm_mirror::bucket_of(&kind) else {
            attempt.retire("relayed for a kind with no bucket").await?;
            out.failed += 1;
            continue;
        };
        match osm_mirror::elements_off_box(&body, &bbox) {
            Ok(0) => {}
            Ok(n) => {
                attempt
                    .failed(&format!(
                        "relayed answer has {n} element(s) outside its box"
                    ))
                    .await?;
                out.failed += 1;
                continue;
            }
            Err(e) => {
                attempt.failed(&format!("relayed answer: {e:#}")).await?;
                out.failed += 1;
                continue;
            }
        }
        let features = match osm_mirror::features_from_body(&body, venue_tags) {
            Ok(f) => f,
            Err(e) => {
                attempt.failed(&format!("relayed answer: {e:#}")).await?;
                out.failed += 1;
                continue;
            }
        };
        drop(body);
        let written = osm_mirror::upsert_features(pool, &features).await?;
        // After the rows, as the drain writes it: coverage promises an area
        // the mirror can answer.
        osm_mirror::record_coverage(pool, bucket, &bbox, osm_mirror::vocab_for(bucket, &vocab))
            .await?;
        attempt.done().await?;
        out.fetched += 1;
        out.rows_written += written;
        tracing::info!(
            "  relayed {bucket} {:.4},{:.4} features={} rows={written}",
            (bbox.min_lat + bbox.max_lat) / 2.0,
            (bbox.min_lon + bbox.max_lon) / 2.0,
            features.len(),
        );
    }
    Ok(out)
}

/// A gzipped answer as text, refused past [`MAX_UNPACKED_BYTES`].
pub fn unpack(gz: &[u8]) -> Result<String> {
    let mut text = String::new();
    flate2::read::GzDecoder::new(gz)
        .take(MAX_UNPACKED_BYTES + 1)
        .read_to_string(&mut text)
        .context("the relayed answer is not gzipped UTF-8")?;
    anyhow::ensure!(
        text.len() as u64 <= MAX_UNPACKED_BYTES,
        "the relayed answer unpacks past {MAX_UNPACKED_BYTES} bytes"
    );
    Ok(text)
}
