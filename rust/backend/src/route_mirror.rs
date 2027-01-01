//! The bus and rail route mirrors (`bus_route_cache`, `rail_stops_cache`), one
//! tile at a time.
//!
//! The daily refresh jobs queue their due tiles ([`queue_kind`], [`queue_key`]),
//! the extract job answers them from Geofabrik extracts (`extract_drain`), and
//! each answer is merged here ([`merge_tile`]).
//!
//! A tile's query fetches every member node of the relations it touches, so a
//! relation reads the same from any tile: whichever tile answered last holds it.
//!
//! Buses change their way, and days stay as they were: what a bus route read before the map
//! said otherwise goes to `bus_route_past` with the day until which it stood, and a day asks
//! for the routes of its time (`classification_inputs::bus_route_cache`). A rail service
//! keeps its way; what changes there is the mapping, so every day is read with the newest.

use std::collections::BTreeSet;

use anyhow::{Context, Result};
use sqlx::MySqlPool;

use crate::lean::{ExtractedRoute, MirrorTile};
use crate::osm_mirror::OsmId;

/// The two route mirrors, by the mode `lean::extract_routes` takes.
pub const MODES: [&str; 2] = ["bus", "rail"];

/// The queue kind a mode's tiles wait under.
pub fn queue_kind(mode: &str) -> String {
    format!("routes_{mode}")
}

/// The mode a queue kind is for; `None` for the other kinds.
pub fn mode_of(kind: &str) -> Option<&'static str> {
    let m = kind.strip_prefix("routes_")?;
    MODES.into_iter().find(|x| *x == m)
}

/// A tile's queue key: its four bounds as Rust prints an `f64`, which reads back
/// exactly, so the device is asked for the box the plan made.
pub fn queue_key(t: &MirrorTile) -> String {
    format!("{},{},{},{}", t.min_lat, t.min_lon, t.max_lat, t.max_lon)
}

/// The tile a [`queue_key`] names.
pub fn parse_queue_key(key: &str) -> Option<MirrorTile> {
    let mut it = key.split(',').map(str::parse::<f64>);
    let (Some(Ok(min_lat)), Some(Ok(min_lon)), Some(Ok(max_lat)), Some(Ok(max_lon)), None) =
        (it.next(), it.next(), it.next(), it.next(), it.next())
    else {
        return None;
    };
    let t = MirrorTile {
        min_lat,
        max_lat,
        min_lon,
        max_lon,
    };
    (t.min_lat < t.max_lat && t.min_lon < t.max_lon).then_some(t)
}

/// Record that these tiles answered, in the transaction that stores their rows.
pub async fn mark_refreshed(
    tx: &mut sqlx::Transaction<'_, sqlx::MySql>,
    mode: &str,
    keys: &[String],
) -> Result<()> {
    for key in keys {
        sqlx::query(
            "INSERT INTO osm_mirror_tile (mode, tile_key, refreshed_at) \
             VALUES (?, ?, NOW()) \
             ON DUPLICATE KEY UPDATE refreshed_at = VALUES(refreshed_at)",
        )
        .bind(mode)
        .bind(key)
        .execute(&mut **tx)
        .await
        .with_context(|| format!("recording tile {key} as refreshed"))?;
    }
    Ok(())
}

/// Keep what the map has said of bus route `id` until today, where it says something else
/// now, or (`None`) nothing. The first change of a day stands: that is what was read until
/// then.
async fn keep_bus(
    tx: &mut sqlx::Transaction<'_, sqlx::MySql>,
    id: OsmId,
    now: Option<(&ExtractedRoute, &str)>,
) -> Result<()> {
    sqlx::query(
        "INSERT INTO bus_route_past (osm_relation_id, until_day, route_ref, route_name, stops_json) \
         SELECT osm_relation_id, CURDATE(), route_ref, route_name, stops_json \
         FROM bus_route_cache \
         WHERE osm_relation_id = ? AND NOT (BINARY route_ref <=> BINARY ? \
           AND BINARY route_name <=> BINARY ? AND BINARY stops_json <=> BINARY ?) \
         ON DUPLICATE KEY UPDATE bus_route_past.until_day = bus_route_past.until_day",
    )
    .bind(id)
    .bind(now.map(|(r, _)| r.route_ref.as_deref().unwrap_or("")))
    .bind(now.and_then(|(r, _)| r.route_name.as_deref()))
    .bind(now.map(|(_, stops)| stops))
    .execute(&mut **tx)
    .await
    .with_context(|| format!("keeping bus route {id}"))?;
    Ok(())
}

/// Replace one tile's rows with what its answer holds, and mark it refreshed,
/// in one transaction; what a bus row said before is kept (`bus_route_past`). Upserts: a
/// relation held under another tile moves to this one. Returns the rows written.
pub async fn merge_tile(
    pool: &MySqlPool,
    mode: &str,
    tile: &MirrorTile,
    routes: &[ExtractedRoute],
) -> Result<u64> {
    let key = crate::lean::tile_key(tile);
    let stops: Vec<String> = routes
        .iter()
        .map(|r| serde_json::to_string(&r.stops))
        .collect::<Result<_, _>>()?;
    let answered: BTreeSet<OsmId> = routes.iter().map(|r| r.osm_relation_id).collect();
    let mut tx = pool.begin().await.context("opening a tile merge")?;
    // The table name cannot be bound and the SQL must stay literal for
    // `DL-SQLX-SCHEMA-TRUTH`, so each arm names its own statements.
    match mode {
        "bus" => {
            let held: Vec<OsmId> = sqlx::query_scalar(
                "SELECT osm_relation_id FROM bus_route_cache WHERE tile_key = ?",
            )
            .bind(&key)
            .fetch_all(&mut *tx)
            .await
            .with_context(|| format!("reading bus tile {key}"))?;
            for id in held.into_iter().filter(|id| !answered.contains(id)) {
                keep_bus(&mut tx, id, None).await?;
            }
            for (r, s) in routes.iter().zip(&stops) {
                keep_bus(&mut tx, r.osm_relation_id, Some((r, s))).await?;
            }
            sqlx::query("DELETE FROM bus_route_cache WHERE tile_key = ?")
                .bind(&key)
                .execute(&mut *tx)
                .await
                .with_context(|| format!("clearing bus tile {key}"))?;
            for (r, s) in routes.iter().zip(&stops) {
                sqlx::query(
                    "INSERT INTO bus_route_cache (osm_relation_id, route_ref, route_name, stops_json, tile_key) \
                     VALUES (?, ?, ?, ?, ?) \
                     ON DUPLICATE KEY UPDATE route_ref = VALUES(route_ref), route_name = VALUES(route_name), \
                       stops_json = VALUES(stops_json), tile_key = VALUES(tile_key), computed_at = CURRENT_TIMESTAMP",
                )
                .bind(r.osm_relation_id)
                .bind(r.route_ref.as_deref().unwrap_or(""))
                .bind(r.route_name.as_deref())
                .bind(s)
                .bind(&key)
                .execute(&mut *tx)
                .await
                .with_context(|| format!("writing route {}", r.osm_relation_id))?;
            }
        }
        "rail" => {
            sqlx::query("DELETE FROM rail_stops_cache WHERE tile_key = ?")
                .bind(&key)
                .execute(&mut *tx)
                .await
                .with_context(|| format!("clearing rail tile {key}"))?;
            for (r, s) in routes.iter().zip(&stops) {
                sqlx::query(
                    "INSERT INTO rail_stops_cache (osm_relation_id, route_type, line_ref, line_name, stops_json, tile_key) \
                     VALUES (?, ?, ?, ?, ?, ?) \
                     ON DUPLICATE KEY UPDATE route_type = VALUES(route_type), line_ref = VALUES(line_ref), \
                       line_name = VALUES(line_name), stops_json = VALUES(stops_json), \
                       tile_key = VALUES(tile_key), computed_at = CURRENT_TIMESTAMP",
                )
                .bind(r.osm_relation_id)
                .bind(r.route_type.as_deref().unwrap_or(""))
                .bind(r.route_ref.as_deref())
                .bind(r.route_name.as_deref())
                .bind(s)
                .bind(&key)
                .execute(&mut *tx)
                .await
                .with_context(|| format!("writing relation {}", r.osm_relation_id))?;
            }
        }
        other => anyhow::bail!("no route mirror for mode {other:?}"),
    }
    mark_refreshed(&mut tx, mode, std::slice::from_ref(&key)).await?;
    tx.commit().await.context("committing a tile merge")?;
    Ok(routes.len() as u64)
}

/// Retire the rows no future run can reach, not answered in `days`: those under a tile the
/// plan can no longer name, and those from before tiles had names. The grid moves with the
/// mined places, so a shifted box renames every tile, and the per-tile `DELETE` names only
/// current keys; old rows would reach the bus matcher for ever. What a bus row said is
/// kept (`bus_route_past`). Returns the rows retired.
pub async fn retire_unplannable(
    pool: &MySqlPool,
    mode: &str,
    planned: &BTreeSet<String>,
    days: i64,
) -> Result<u64> {
    let mut tx = pool.begin().await.context("opening the retirement")?;
    let present: Vec<(OsmId, Option<String>)> = match mode {
        "bus" => sqlx::query_as(
            "SELECT osm_relation_id, tile_key FROM bus_route_cache \
             WHERE computed_at < DATE_SUB(NOW(), INTERVAL ? DAY)",
        ),
        "rail" => sqlx::query_as(
            "SELECT osm_relation_id, tile_key FROM rail_stops_cache \
             WHERE computed_at < DATE_SUB(NOW(), INTERVAL ? DAY)",
        ),
        other => anyhow::bail!("no route mirror for mode {other:?}"),
    }
    .bind(days)
    .fetch_all(&mut *tx)
    .await
    .with_context(|| format!("listing the old {mode} routes"))?;
    let mut retired = 0u64;
    for (id, key) in present {
        if key.is_some_and(|k| planned.contains(&k)) {
            continue;
        }
        if mode == "bus" {
            keep_bus(&mut tx, id, None).await?;
            sqlx::query("DELETE FROM bus_route_cache WHERE osm_relation_id = ?")
        } else {
            sqlx::query("DELETE FROM rail_stops_cache WHERE osm_relation_id = ?")
        }
        .bind(id)
        .execute(&mut *tx)
        .await
        .with_context(|| format!("retiring {mode} route {id}"))?;
        retired += 1;
    }
    tx.commit().await.context("committing the retirement")?;
    Ok(retired)
}
