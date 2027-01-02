//! The learned places as the database holds them: `focus_places`, a row a place, and
//! `focus_visits`, his visits to each. The weekly job (`cli/refresh.rs`) learns them again from
//! the decoded days; which visits are at one place is `Verified.Geo.FocusPlaces`'.

use anyhow::{Context, Result};

use health_api::v1::PlaceId;

use crate::lean::LearnedPlace;

/// Where the app read him standing and where walking, in order of time.
#[derive(Debug, Default)]
pub struct Stretches {
    /// His stays, not the waits on a platform.
    pub stops: Vec<(i64, i64)>,
    pub walks: Vec<(i64, i64)>,
}

/// What the app read on the days `[from_unix, to_unix)` are on.
pub async fn stretches(
    pool: &sqlx::MySqlPool,
    user_id: &str,
    from_unix: i64,
    to_unix: i64,
) -> Result<Stretches> {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Segment {
        start_ts: i64,
        end_ts: i64,
        mode: String,
        wait_station: Option<String>,
    }
    let days: Vec<String> = sqlx::query_scalar(
        "SELECT segments_json FROM decoded_days \
         WHERE user_id = ? AND date >= DATE(FROM_UNIXTIME(?)) AND date < DATE(FROM_UNIXTIME(?)) \
         ORDER BY date",
    )
    .bind(user_id)
    .bind(from_unix)
    .bind(to_unix)
    .fetch_all(pool)
    .await
    .context("reading the decoded days")?;
    let mut read = Stretches::default();
    for day in &days {
        let segments: Vec<Segment> =
            serde_json::from_str(day).context("decoded_days.segments_json")?;
        for s in segments {
            match s.mode.as_str() {
                "stationary" if s.wait_station.is_none() => &mut read.stops,
                "walking" => &mut read.walks,
                _ => continue,
            }
            .push((s.start_ts, s.end_ts));
        }
    }
    Ok(read)
}

/// The places there are, as `[id, latBits, lonBits, firstSeenTs]`. Two sqlx traps seen only on
/// real rows: DECIMAL(9,6) centroids are cast to CHAR and parsed, and INT UNSIGNED
/// `id`/`first_seen_ts` are not `i64`.
pub async fn rows(pool: &sqlx::MySqlPool, user_id: &str) -> Result<Vec<serde_json::Value>> {
    let rows: Vec<(u32, String, String, u32)> = sqlx::query_as(
        "SELECT id, CAST(centroid_lat AS CHAR), CAST(centroid_lon AS CHAR), first_seen_ts \
         FROM focus_places WHERE user_id = ?",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .context("reading focus_places")?;
    rows.into_iter()
        .map(|(id, lat, lon, first_seen)| {
            Ok(serde_json::json!([
                id,
                crate::fold_payload::bits(lat.parse()?),
                crate::fold_payload::bits(lon.parse()?),
                first_seen
            ]))
        })
        .collect()
}

/// His visits to the learned places that overlap `[from_unix, to_unix)`, each with its place.
pub async fn visits(
    pool: &sqlx::MySqlPool,
    user_id: &str,
    from_unix: i64,
    to_unix: i64,
) -> Result<Vec<(PlaceId, crate::lean::Visit)>> {
    let rows: Vec<(u32, u32, u32, String, String)> = sqlx::query_as(
        "SELECT place_id, start_ts, end_ts, CAST(lat AS CHAR), CAST(lon AS CHAR) \
         FROM focus_visits WHERE user_id = ? AND end_ts > ? AND start_ts < ? ORDER BY start_ts",
    )
    .bind(user_id)
    .bind(from_unix)
    .bind(to_unix)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading focus_visits for {user_id}"))?;
    rows.into_iter()
        .map(|(place, start_ts, end_ts, lat, lon)| {
            Ok((
                PlaceId(i64::from(place)),
                crate::lean::Visit {
                    start_ts: i64::from(start_ts),
                    end_ts: i64::from(end_ts),
                    lat: lat.parse().context("focus_visits.lat")?,
                    lon: lon.parse().context("focus_visits.lon")?,
                },
            ))
        })
        .collect()
}

/// What a place is called, by what the map has there.
#[derive(Default)]
pub struct Called {
    pub label: Option<String>,
    pub kind: Option<String>,
    /// The map could not answer for all of it.
    pub missed: bool,
}

/// A constant, not a measured spread: four call sites read this column, one
/// only notices values above 40 m, and every stored row carries 25.
const RADIUS_M: i64 = 25;

/// Write what was learned: every place with his visits to it, and none of the rows `gone`. In the
/// caller's transaction, or a half-applied relearning reads as places he stopped going to.
pub async fn store(
    tx: &mut sqlx::MySqlConnection,
    user_id: &str,
    places: &[LearnedPlace],
    gone: &[PlaceId],
    called: impl Fn(&LearnedPlace) -> Called,
) -> Result<()> {
    if !gone.is_empty() {
        // `QueryBuilder`, not `format!`: an interpolated SQL string trips the
        // audit lint, and this statement has a variable-length parameter list.
        let mut qb: sqlx::QueryBuilder<sqlx::MySql> =
            sqlx::QueryBuilder::new("DELETE FROM focus_places WHERE id IN (");
        let mut sep = qb.separated(", ");
        for id in gone {
            sep.push_bind(id.0);
        }
        qb.push(")");
        qb.build()
            .execute(&mut *tx)
            .await
            .context("deleting stale focus_places")?;
    }
    sqlx::query("DELETE FROM focus_visits WHERE user_id = ?")
        .bind(user_id)
        .execute(&mut *tx)
        .await
        .context("clearing focus_visits")?;

    for p in places {
        let (Some(first), Some(last_seen)) = (p.visits.first(), p.visits.last().map(|v| v.end_ts))
        else {
            continue;
        };
        let Called {
            label,
            kind,
            missed,
        } = called(p);
        // A place the mirror could not answer for keeps its stored label when
        // the vote came out empty: no answer is not "no venue". A vote that
        // answered empty clears it.
        let keep_label = label.is_none() && missed;
        let id = if let Some(old_id) = p.old_id {
            // The UPDATE preserves `id` and `first_seen_ts`: downstream
            // references hold the id, and a re-mine must not look like a new
            // place.
            sqlx::query(
                "UPDATE focus_places SET centroid_lat = ?, centroid_lon = ?, radius_m = ?, \
                   total_dwell_sec = ?, visit_count = ?, unique_days = ?, last_seen_ts = ?, \
                   display_name = ?, sleep_hours = ?, \
                   amenity_label = IF(?, amenity_label, ?), amenity_kind = IF(?, amenity_kind, ?), \
                   hour_profile = ?, refreshed_at = CURRENT_TIMESTAMP \
                 WHERE id = ?",
            )
            .bind(p.lat)
            .bind(p.lon)
            .bind(RADIUS_M)
            .bind(p.dwell_sec)
            .bind(p.visits.len() as i64)
            .bind(p.unique_days)
            .bind(last_seen)
            .bind(&p.display_name)
            .bind(p.sleep_hours.round() as i64)
            .bind(keep_label)
            .bind(&label)
            .bind(keep_label)
            .bind(&kind)
            .bind(&p.hour_profile)
            .bind(old_id.0)
            .execute(&mut *tx)
            .await
            .with_context(|| format!("updating focus_place {old_id}"))?;
            old_id
        } else {
            let inserted = sqlx::query(
                "INSERT INTO focus_places (user_id, centroid_lat, centroid_lon, radius_m, \
                   total_dwell_sec, visit_count, unique_days, first_seen_ts, last_seen_ts, \
                   display_name, sleep_hours, amenity_label, amenity_kind, hour_profile) \
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )
            .bind(user_id)
            .bind(p.lat)
            .bind(p.lon)
            .bind(RADIUS_M)
            .bind(p.dwell_sec)
            .bind(p.visits.len() as i64)
            .bind(p.unique_days)
            .bind(first.start_ts)
            .bind(last_seen)
            .bind(&p.display_name)
            .bind(p.sleep_hours.round() as i64)
            .bind(&label)
            .bind(&kind)
            .bind(&p.hour_profile)
            .execute(&mut *tx)
            .await
            .context("inserting a focus_place")?;
            PlaceId(i64::try_from(inserted.last_insert_id()).context("a place's id")?)
        };
        for visits in p.visits.chunks(200) {
            let mut qb: sqlx::QueryBuilder<sqlx::MySql> = sqlx::QueryBuilder::new(
                "INSERT INTO focus_visits (user_id, start_ts, end_ts, place_id, lat, lon) ",
            );
            qb.push_values(visits, |mut row, v| {
                row.push_bind(user_id)
                    .push_bind(v.start_ts)
                    .push_bind(v.end_ts)
                    .push_bind(id.0)
                    .push_bind(v.lat)
                    .push_bind(v.lon);
            });
            qb.build()
                .execute(&mut *tx)
                .await
                .with_context(|| format!("writing the visits to focus_place {id}"))?;
        }
    }
    Ok(())
}
