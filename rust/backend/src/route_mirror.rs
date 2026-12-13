//! The bus and rail route mirrors (`bus_route_cache`, `rail_stops_cache`), one
//! tile at a time.
//!
//! Overpass refuses the server, so the daily refresh jobs queue their due tiles
//! ([`queue_kind`], [`queue_key`]) and the owner's devices ask for them through
//! the relay (`osm_relay`); each answer is merged here ([`merge_tile`]).
//!
//! A tile's query fetches every member node of the relations it touches, so a
//! relation reads the same from any tile: whichever tile answered last holds it.

use anyhow::{Context, Result};
use sqlx::MySqlPool;

use crate::lean::{ExtractedRoute, MirrorTile};

/// The two route mirrors, by the mode `lean::overpass_query` names.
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

/// Replace one tile's rows with what its answer holds, and mark it refreshed,
/// in one transaction. Upserts: a relation held under another tile moves to
/// this one. Returns the rows written.
pub async fn merge_tile(
    pool: &MySqlPool,
    mode: &str,
    tile: &MirrorTile,
    routes: &[ExtractedRoute],
) -> Result<u64> {
    let key = crate::lean::tile_key(tile);
    let mut tx = pool.begin().await.context("opening a tile merge")?;
    // The table name cannot be bound and the SQL must stay literal for
    // `DL-SQLX-SCHEMA-TRUTH`, so each arm names its own statements.
    match mode {
        "bus" => {
            sqlx::query("DELETE FROM bus_route_cache WHERE tile_key = ?")
                .bind(&key)
                .execute(&mut *tx)
                .await
                .with_context(|| format!("clearing bus tile {key}"))?;
            for r in routes {
                sqlx::query(
                    "INSERT INTO bus_route_cache (osm_relation_id, route_ref, route_name, stops_json, tile_key) \
                     VALUES (?, ?, ?, ?, ?) \
                     ON DUPLICATE KEY UPDATE route_ref = VALUES(route_ref), route_name = VALUES(route_name), \
                       stops_json = VALUES(stops_json), tile_key = VALUES(tile_key), computed_at = CURRENT_TIMESTAMP",
                )
                .bind(r.osm_relation_id)
                .bind(r.route_ref.as_deref().unwrap_or(""))
                .bind(r.route_name.as_deref())
                .bind(serde_json::to_string(&r.stops)?)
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
            for r in routes {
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
                .bind(serde_json::to_string(&r.stops)?)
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
