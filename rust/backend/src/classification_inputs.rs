//! The day's inputs, read from the database and PhoneTrack.
//!
//! The output is a `serde_json::Value`, not a struct: it is the fixture's
//! `inputs` block, so field order and number rendering are part of the
//! contract (`serde_json` keeps insertion order).
//!
//! Numbers render as JS renders them ([`js_num`]: `25`, never `25.0`), and
//! every numeric read refuses a value it cannot decode ([`num`]) rather than
//! defaulting: a defaulted centroid is a plausible wrong place.

use anyhow::{Context, Result};
use health_api::v1::PlaceId;
use serde_json::{Map, Value, json};
use sqlx::{MySqlPool, Row, TypeInfo as _, ValueRef as _};

/// A numeric column as `f64`, however the driver hands it over: float,
/// integer, unsigned, or a numeric string. Anything else is an error, never a
/// default.
fn num(row: &sqlx::mysql::MySqlRow, col: &str) -> Result<f64> {
    num_opt(row, col)?.with_context(|| format!("{col} is NULL"))
}

/// The same, for a column that may be NULL. `None` stays `None`; a value that
/// will not decode is still an error.
///
/// Decoded as the type the server says it is, since sqlx decodes a column only as
/// that. DECIMAL columns are cast to CHAR in the SQL and parsed here: sqlx cannot
/// decode a DECIMAL without the `rust_decimal` feature, and a correctly rounded
/// `parse::<f64>` yields the double the text denotes.
fn num_opt(row: &sqlx::mysql::MySqlRow, col: &str) -> Result<Option<f64>> {
    let value = row
        .try_get_raw(col)
        .with_context(|| format!("reading {col}"))?;
    if value.is_null() {
        return Ok(None);
    }
    let kind = value.type_info().name().to_owned();
    let decoded: Result<f64> = match kind.as_str() {
        "FLOAT" | "DOUBLE" => row.try_get(col).map_err(Into::into),
        // `focus_places.id` is one: a distinct sqlx type.
        k if k.ends_with("UNSIGNED") => row
            .try_get::<u64, _>(col)
            .map(|v| v as f64)
            .map_err(Into::into),
        k if k == "BOOLEAN" || k.ends_with("INT") => row
            .try_get::<i64, _>(col)
            .map(|v| v as f64)
            .map_err(Into::into),
        _ => row
            .try_get::<String, _>(col)
            .map_err(Into::into)
            .and_then(|raw| {
                raw.parse()
                    .with_context(|| format!("{raw:?} is not a number"))
            }),
    };
    decoded
        .map(Some)
        .with_context(|| format!("decoding {col}, a {kind}"))
}

/// A `f64` rendered as `JSON.stringify` renders a JS number: an integral value
/// without a fraction (`25`, not `25.0`). Not a cast: most values here are
/// genuinely fractional.
pub fn js_num(v: f64) -> Value {
    // Within i64's range an integral f64 converts exactly; beyond it, and for
    // NaN or an infinity, `as i64` would saturate, so those stay floats.
    if v.fract() == 0.0
        && v.is_finite()
        && (-9.223_372_036_854_776e18..=9.223_372_036_854_776e18).contains(&v)
    {
        json!(v as i64)
    } else {
        json!(v)
    }
}

/// `num_opt` rendered as JSON — `null` stays null rather than becoming zero.
fn num_json(row: &sqlx::mysql::MySqlRow, col: &str) -> Result<Value> {
    Ok(num_opt(row, col)?.map_or(Value::Null, js_num))
}

/// How far from a day a visit may lie and still be read: a day past what Lean keeps
/// (`FocusPlaces.VISITS_REACH_S`), which decides.
const VISITS_READ_S: i64 = 181 * 86_400;

/// The learned places as the day `[start_unix, end_unix)` is read with them: where his visits
/// were of the half year either side of it, on other days than it; on a lone day, without
/// another in that time, where he was on any. Until the first relearning has dated any, the
/// rows as they stand. `hour_profile` is comma-separated per-mille integers
/// ([`parse_hour_profile`]).
pub async fn known_places(
    pool: &MySqlPool,
    user_id: &str,
    start_unix: i64,
    end_unix: i64,
) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT id, CAST(centroid_lat AS CHAR) AS centroid_lat, \
         CAST(centroid_lon AS CHAR) AS centroid_lon, radius_m, display_name, sleep_hours, \
         amenity_label, unique_days, hour_profile, total_dwell_sec, visit_count \
         FROM focus_places WHERE user_id = ?",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading focus_places for {user_id}"))?;
    let dated: i64 =
        sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM focus_visits WHERE user_id = ?)")
            .bind(user_id)
            .fetch_one(pool)
            .await
            .context("looking for dated visits")?;
    let around: Option<std::collections::HashMap<PlaceId, crate::lean::PlaceAround>> = if dated == 0
    {
        None
    } else {
        let mut now: Vec<(PlaceId, String)> = Vec::new();
        for r in &rows {
            let name: Option<String> = r.try_get("display_name").context("display_name")?;
            if let Some(name) = name {
                now.push((PlaceId(num(r, "id")? as i64), name));
            }
        }
        let mut visits = crate::learned_places::visits(
            pool,
            user_id,
            start_unix - VISITS_READ_S,
            end_unix + VISITS_READ_S,
        )
        .await?;
        if visits
            .iter()
            .all(|(_, v)| v.end_ts > start_unix && v.start_ts < end_unix)
        {
            visits = crate::learned_places::visits(pool, user_id, 0, i64::MAX).await?;
        }
        Some(
            crate::lean::places_around(&visits, start_unix, end_unix, &now)?
                .into_iter()
                .map(|p| (p.id, p))
                .collect(),
        )
    };

    // Every numeric is required: a centroid of 0.0 is a real place, in the Gulf
    // of Guinea.
    let mut out: Vec<Value> = Vec::with_capacity(rows.len());
    for r in &rows {
        let id = PlaceId(num(r, "id")? as i64);
        let mut place = json!({
            "id": id,
            "centroidLat": js_num(num(r, "centroid_lat")?),
            "centroidLon": js_num(num(r, "centroid_lon")?),
            "radiusM": js_num(num(r, "radius_m")?),
            "displayName": r.try_get::<Option<String>, _>("display_name").context("display_name")?,
            // An unmined row has no sleep evidence: zero hours.
            "sleepHours": js_num(num_opt(r, "sleep_hours")?.unwrap_or(0.0)),
            "amenityLabel": r.try_get::<Option<String>, _>("amenity_label").context("amenity_label")?,
            "uniqueDays": num_opt(r, "unique_days")?.map(|v| v as i64),
            "hourProfile": parse_hour_profile(
                r.try_get::<Option<String>, _>("hour_profile").context("hour_profile")?.as_deref(),
            ),
            "totalDwellSec": js_num(num(r, "total_dwell_sec")?),
            "visitCount": num_opt(r, "visit_count")?.map(|v| v as i64),
        });
        if let Some(around) = &around {
            // Not one of the day's.
            let Some(p) = around.get(&id) else { continue };
            place["displayName"] = json!(p.display_name);
            place["centroidLat"] = js_num(p.lat);
            place["centroidLon"] = js_num(p.lon);
            place["sleepHours"] = js_num(p.sleep_hours);
            place["uniqueDays"] = json!(p.unique_days);
            place["hourProfile"] = parse_hour_profile(Some(&p.hour_profile));
            place["totalDwellSec"] = json!(p.dwell_sec);
            place["visitCount"] = json!(p.visits);
        }
        out.push(place);
    }
    Ok(Value::Array(out))
}

/// A stored hour profile as 24 fractions, or `null` when it cannot be read.
///
/// The column holds per-mille integers joined by commas (`59,58,56,…`), not
/// JSON. `null` means "no time-of-day signal"; an empty array would instead
/// claim every hour is equally unlikely. A wrong length is rejected whole, and
/// an empty bucket reads as 0.
pub fn parse_hour_profile(raw: Option<&str>) -> Value {
    let Some(s) = raw.filter(|s| !s.is_empty()) else {
        // A row mined before the column existed has nothing to say.
        return Value::Null;
    };
    let parts: Vec<&str> = s.split(',').collect();
    if parts.len() != HOUR_BUCKETS {
        tracing::warn!(
            "focus_places.hour_profile has {} bucket(s), not {HOUR_BUCKETS} — ignoring it",
            parts.len()
        );
        return Value::Null;
    }
    let mut out = Vec::with_capacity(HOUR_BUCKETS);
    for p in parts {
        let t = p.trim();
        let n = if t.is_empty() {
            0.0
        } else {
            match t.parse::<f64>() {
                Ok(v) if !v.is_nan() => v,
                _ => {
                    tracing::warn!(
                        "focus_places.hour_profile has a non-numeric bucket {p:?} — ignoring it"
                    );
                    return Value::Null;
                }
            }
        };
        // `js_num`: a zero bucket renders as `0`.
        out.push(js_num(n / 1000.0));
    }
    Value::Array(out)
}

/// Hours in a day, and the length a stored profile must have.
const HOUR_BUCKETS: usize = 24;

/// The instant the step stream is complete to (Unix seconds): the watch's last
/// sync, from `device_battery_log.ts_utc`. A later minute with no step row is
/// not synced yet, not still. `null` when no row carries it.
pub async fn steps_through(pool: &MySqlPool, user_id: &str) -> Result<Value> {
    let newest: Option<String> = sqlx::query_scalar(
        "SELECT CAST(MAX(ts_utc) AS CHAR) FROM device_battery_log WHERE user_id = ?",
    )
    .bind(user_id)
    .fetch_one(pool)
    .await
    .with_context(|| format!("reading the newest watch sync for {user_id}"))?;
    Ok(match newest {
        Some(ts) => {
            let t = chrono::NaiveDateTime::parse_from_str(&ts, "%Y-%m-%d %H:%M:%S")
                .with_context(|| format!("unreadable watch sync instant {ts:?}"))?;
            json!(t.and_utc().timestamp())
        }
        None => Value::Null,
    })
}

/// The phone's newest fix on record, whenever it was (`motion_log`): the day
/// goes on by it when the watch is silent (`decode_freshness::reach`).
pub async fn last_report(pool: &MySqlPool, user_id: &str) -> Result<Option<i64>> {
    let newest: Option<i64> =
        sqlx::query_scalar("SELECT CAST(MAX(ts) AS SIGNED) FROM motion_log WHERE user_id = ?")
            .bind(user_id)
            .fetch_one(pool)
            .await
            .with_context(|| format!("reading the newest fix for {user_id}"))?;
    Ok(newest)
}

/// A fix of the phone, as the OwnTracks proxy keeps each that passes (`motion_log`).
#[derive(Debug, Clone, Copy)]
pub struct PhoneFix {
    pub ts: i64,
    pub lat: f64,
    pub lon: f64,
    pub acc: Option<i16>,
}

/// The phone's newest fix.
pub async fn newest_fix(pool: &MySqlPool, user_id: &str) -> Result<Option<PhoneFix>> {
    // `ts` is INT UNSIGNED: decoded as u32, as sqlx refuses i64 for it.
    let row: Option<(u32, f64, f64, Option<i16>)> = sqlx::query_as(
        "SELECT ts, lat, lon, acc FROM motion_log WHERE user_id = ? ORDER BY ts DESC LIMIT 1",
    )
    .bind(user_id)
    .fetch_optional(pool)
    .await
    .with_context(|| format!("reading the newest fix for {user_id}"))?;
    Ok(row.map(|(ts, lat, lon, acc)| PhoneFix {
        ts: i64::from(ts),
        lat,
        lon,
        acc,
    }))
}

/// `mode_biometrics`: the per-mode signatures the cadence and speed scorers
/// read. A statistic without samples stays null, not zero.
pub async fn mode_biometrics(pool: &MySqlPool, user_id: &str) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT mode, CAST(hr_mean AS CHAR) AS hr_mean, CAST(hr_std AS CHAR) AS hr_std, \
         hr_sample_count, CAST(cadence_mean AS CHAR) AS cadence_mean, \
         CAST(cadence_std AS CHAR) AS cadence_std, cadence_sample_count, \
         CAST(speed_mean AS CHAR) AS speed_mean, CAST(speed_std AS CHAR) AS speed_std, \
         speed_sample_count, sample_count FROM mode_biometrics WHERE user_id = ?",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading mode_biometrics for {user_id}"))?;

    let mut out: Vec<Value> = Vec::with_capacity(rows.len());
    for r in &rows {
        out.push(json!({
                // A MySQL ENUM, read as a plain string.
            "mode": r.try_get::<String, _>("mode").context("mode")?,
            "hrMean": num_json(r, "hr_mean")?,
            "hrStd": num_json(r, "hr_std")?,
            "hrSampleCount": num_opt(r, "hr_sample_count")?.map(|v| v as i64),
            "cadenceMean": num_json(r, "cadence_mean")?,
            "cadenceStd": num_json(r, "cadence_std")?,
            "cadenceSampleCount": num_opt(r, "cadence_sample_count")?.map(|v| v as i64),
            "speedMean": num_json(r, "speed_mean")?,
            "speedStd": num_json(r, "speed_std")?,
            "speedSampleCount": num_opt(r, "speed_sample_count")?.map(|v| v as i64),
            "sampleCount": num_opt(r, "sample_count")?.map(|v| v as i64),
        }));
    }
    Ok(Value::Array(out))
}

/// His habits over his visits of the half year either side of the day served,
/// `[start_unix, end_unix)`, without the day's own (`VenuePrior.priorsApart`), or
/// `null` where nothing was mined.
pub async fn venue_habits(
    pool: &MySqlPool,
    user_id: &str,
    start_unix: i64,
    end_unix: i64,
) -> Result<Value> {
    let events = habit_events(pool, user_id).await?;
    if events.is_empty() {
        return Ok(Value::Null);
    }
    crate::lean::priors_apart(&events, start_unix, end_unix)
}

/// The visits his habits are counted from, as the weekly miner stored them
/// (`habits.events` of `venue_type_priors`). None, with a warning, from a blob that
/// does not parse: losing the habits must not fail the day.
pub async fn habit_events(
    pool: &MySqlPool,
    user_id: &str,
) -> Result<Vec<crate::lean::WirePriorEvent>> {
    #[derive(serde::Deserialize)]
    struct Blob {
        habits: Habits,
    }
    #[derive(serde::Deserialize)]
    struct Habits {
        events: Vec<crate::lean::WirePriorEvent>,
    }
    let raw: Option<String> =
        sqlx::query_scalar("SELECT priors_json FROM venue_type_priors WHERE user_id = ?")
            .bind(user_id)
            .fetch_optional(pool)
            .await
            .with_context(|| format!("reading venue_type_priors for {user_id}"))?;
    Ok(raw.map_or_else(Vec::new, |raw| {
        serde_json::from_str::<Blob>(&raw).map_or_else(
            |e| {
                tracing::warn!("his habits for {user_id} did not parse ({e}): treating as none");
                Vec::new()
            },
            |b| b.habits.events,
        )
    }))
}

/// The whole `rail_route_cache`. Global, not user-scoped, and small enough to
/// load eagerly — the day looks routes up in memory and ignores the rest.
pub async fn rail_route_cache(pool: &MySqlPool) -> Result<Value> {
    let rows = sqlx::query("SELECT route_key, geometry_json FROM rail_route_cache")
        .fetch_all(pool)
        .await
        .context("reading rail_route_cache")?;
    rows.iter()
        .map(|r| {
            Ok(json!({
                "routeKey": r.try_get::<String, _>("route_key").context("route_key")?,
                "geometryJson": r.try_get::<String, _>("geometry_json").context("geometry_json")?,
            }))
        })
        .collect::<Result<_>>()
        .map(Value::Array)
}

/// The day's `motion_log` rows: per-fix heading, velocity and accuracy.
/// Half-open on the end, so the day's last second is not also the next day's.
pub async fn motion_log(
    pool: &MySqlPool,
    user_id: &str,
    start_utc: i64,
    end_utc: i64,
) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT ts, CAST(lat AS CHAR) AS lat, CAST(lon AS CHAR) AS lon, cog, vel, acc \
         FROM motion_log WHERE user_id = ? AND ts >= ? AND ts < ? ORDER BY ts",
    )
    .bind(user_id)
    .bind(start_utc)
    .bind(end_utc)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading motion_log for {user_id} in [{start_utc}, {end_utc})"))?;

    let mut out: Vec<Value> = Vec::with_capacity(rows.len());
    for r in &rows {
        out.push(json!({
            "ts": num(r, "ts")? as i64,
            "lat": js_num(num(r, "lat")?),
            "lon": js_num(num(r, "lon")?),
            "cogDeg": num_json(r, "cog")?,
            "velKmh": num_json(r, "vel")?,
            "accM": num_json(r, "acc")?,
        }));
    }
    Ok(Value::Array(out))
}

/// Every mirrored OSM bus route as the map had it on `date`: `bus_route_cache`, or what it
/// said before (`bus_route_past`, whose oldest stands for all days before it). A malformed row
/// is dropped: bus naming is additive evidence, so a corrupt row costs a label, never the
/// day.
pub async fn bus_route_cache(pool: &MySqlPool, date: &str) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT osm_relation_id, route_ref, route_name, stops_json FROM bus_route_cache c \
         WHERE NOT EXISTS (SELECT 1 FROM bus_route_past p \
           WHERE p.osm_relation_id = c.osm_relation_id AND p.until_day > ?) \
         UNION ALL \
         SELECT osm_relation_id, route_ref, route_name, stops_json FROM bus_route_past p \
         WHERE p.until_day = (SELECT MIN(q.until_day) FROM bus_route_past q \
           WHERE q.osm_relation_id = p.osm_relation_id AND q.until_day > ?) \
         ORDER BY osm_relation_id",
    )
    .bind(date)
    .bind(date)
    .fetch_all(pool)
    .await
    .context("reading bus_route_cache")?;
    let mut out: Vec<Value> = Vec::with_capacity(rows.len());
    for r in &rows {
        let Some(stops) = stops_array(r, "stops_json")? else {
            continue;
        };
        out.push(json!({
            "routeRef": r.try_get::<String, _>("route_ref").context("route_ref")?,
            "routeName": r.try_get::<Option<String>, _>("route_name").context("route_name")?,
            // BIGINT as i64, so it renders `8336`, not `8336.0`.
            "osmRelationId": num(r, "osm_relation_id")? as i64,
            "stops": stops,
        }));
    }
    Ok(Value::Array(out))
}

/// `rail_stops_cache`: each mirrored rail service's ordered stops, the stations
/// it calls at. Same drop rule as `bus_route_cache`.
pub async fn rail_stops_cache(pool: &MySqlPool) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT osm_relation_id, route_type, line_ref, line_name, stops_json \
         FROM rail_stops_cache",
    )
    .fetch_all(pool)
    .await
    .context("reading rail_stops_cache")?;
    let mut out: Vec<Value> = Vec::with_capacity(rows.len());
    for r in &rows {
        let Some(stops) = stops_array(r, "stops_json")? else {
            continue;
        };
        out.push(json!({
            // `as i64` for the same reason as the bus mirror above.
            "osmRelationId": num(r, "osm_relation_id")? as i64,
            "routeType": r.try_get::<String, _>("route_type").context("route_type")?,
            "lineRef": r.try_get::<Option<String>, _>("line_ref").context("line_ref")?,
            "lineName": r.try_get::<Option<String>, _>("line_name").context("line_name")?,
            "stops": stops,
        }));
    }
    Ok(Value::Array(out))
}

/// The ordered stop array of a `stops_json` blob, or `None`: fewer than two
/// stops cannot anchor a leg's ends, so such a row is no answer.
pub fn parse_stops(raw: &str) -> Option<Value> {
    let parsed: Value = serde_json::from_str(raw).ok()?;
    if parsed.as_array()?.len() < 2 {
        return None;
    }
    Some(parsed)
}

/// `parse_stops` against a column.
fn stops_array(row: &sqlx::mysql::MySqlRow, col: &str) -> Result<Option<Value>> {
    let raw: String = row.try_get(col).with_context(|| col.to_owned())?;
    Ok(parse_stops(&raw))
}

/// The day's stored HSMM decode, or `null` if it was never decoded. Any
/// classifier version: an older row is served while the decode worker replaces
/// it.
pub async fn hsmm_decode(pool: &MySqlPool, user_id: &str, date: &str) -> Result<Value> {
    let row = sqlx::query("SELECT segments_json FROM decoded_days WHERE user_id = ? AND date = ?")
        .bind(user_id)
        .bind(date)
        .fetch_optional(pool)
        .await
        .context("reading decoded_days")?;
    let Some(row) = row else {
        return Ok(Value::Null);
    };
    let raw: String = row.try_get("segments_json").context("segments_json")?;
    // Unlike the mirrors, a corrupt decode is an error: it drives stay
    // attribution, and a day decoded without it is a different day.
    serde_json::from_str(&raw).context("decoded_days.segments_json is not JSON")
}

/// How the day before ended, `{mode, since, placeId, fix}`: the last segment of its
/// decode and the evening's last usable fix, `null` where the phone was silent. Lean
/// makes of them what this day begins in the midst of (`Assemble.initAt`), and where
/// (`Observation.atMidnight`). `null` without a decode.
async fn day_before(pool: &MySqlPool, user_id: &str, date: &str, fixes: &Value) -> Result<Value> {
    let decode = hsmm_decode(pool, user_id, &shift_day(date, -1)?).await?;
    let last = decode.as_array().and_then(|d| d.last());
    let Some(last) = last else {
        return Ok(Value::Null);
    };
    let fix = crate::head::last_usable(fixes.as_array().map_or(&[], Vec::as_slice))?
        .map(|f| crate::head::accuracy_rows(&[f])[0].clone());
    Ok(json!({
        "mode": last["mode"], "since": last["startTs"], "placeId": last["placeId"], "fix": fix,
    }))
}

/// How many days of rides [`ride_ends`] counts: the half year his habits are read over.
const RIDE_ENDS_DAYS: i64 = 182;

/// How often his rides ended where, `[board, alight, rides]`, by the decodes of the half
/// year before the day: what a ride still under way is likely to be on its way to
/// (`Verified.Hsmm.RideAhead`).
pub async fn ride_ends(pool: &MySqlPool, user_id: &str, date: &str) -> Result<Value> {
    let rows = sqlx::query(
        "SELECT r.board, r.alight, COUNT(*) AS rides \
         FROM decoded_days d, JSON_TABLE(d.segments_json, '$[*]' COLUMNS ( \
             mode VARCHAR(16) PATH '$.mode', \
             board VARCHAR(128) PATH '$.boardStation', \
             alight VARCHAR(128) PATH '$.alightStation')) r \
         WHERE d.user_id = ? AND d.date >= ? AND d.date < ? AND r.mode = 'train' \
           AND r.board IS NOT NULL AND r.alight IS NOT NULL \
         GROUP BY r.board, r.alight ORDER BY r.board, r.alight",
    )
    .bind(user_id)
    .bind(shift_day(date, -RIDE_ENDS_DAYS)?)
    .bind(date)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading the rides before {date}"))?;
    rows.iter()
        .map(|r| {
            Ok(json!([
                r.try_get::<String, _>("board").context("board")?,
                r.try_get::<String, _>("alight").context("alight")?,
                r.try_get::<i64, _>("rides").context("rides")?,
            ]))
        })
        .collect::<Result<_>>()
        .map(Value::Array)
}

/// The classifier version, declared once. Bumped when a typical day's output
/// would change: a stored decode of another version is stale and re-decoded.
pub const CLASSIFIER_VERSION: i32 = 28;

/// The main-sleep windows bracketing this day: this morning's (filed under
/// today) and tonight's (filed under tomorrow). Every main sleep of each date
/// is read, since naps can be marked main; `DayChain.distinctSleepWindows`
/// picks. By the recorded instants: a Google row's wall clock names no zone, and
/// a night abroad read in the home one is hours off.
pub async fn sleep_windows(pool: &MySqlPool, user_id: &str, date: &str) -> Result<Value> {
    let mut out: Vec<Value> = Vec::new();
    for d in [date.to_string(), next_date_string(date)?] {
        let rows = sqlx::query(
            "SELECT start_time_utc, end_time_utc, tz, minutes_asleep FROM sleep \
             WHERE user_id = ? AND date = ? AND is_main_sleep = 1 ORDER BY start_time",
        )
        .bind(user_id)
        .bind(&d)
        .fetch_all(pool)
        .await
        .with_context(|| format!("reading sleep for {d}"))?;
        for row in rows {
            out.push(json!({
                "startTs": instant_ts(&row, "start_time_utc")?,
                "endTs": instant_ts(&row, "end_time_utc")?,
                "tz": row.try_get::<Option<String>, _>("tz").context("sleep.tz")?,
                // NULL is 0: an unknown duration is no reason to drop a window
                // whose bounds are known. `as i64` renders `553`, not `553.0`.
                "minutesAsleep": num_opt(&row, "minutes_asleep")?.unwrap_or(0.0) as i64,
            }));
        }
    }
    Ok(Value::Array(out))
}

/// A DATETIME column that holds an instant in UTC, as a Unix timestamp.
fn instant_ts(row: &sqlx::mysql::MySqlRow, col: &str) -> Result<i64> {
    let at: chrono::NaiveDateTime = row
        .try_get(col)
        .with_context(|| format!("sleep.{col} is no instant"))?;
    Ok(at.and_utc().timestamp())
}

/// `date` plus one day, as `YYYY-MM-DD`.
pub fn next_date_string(date: &str) -> Result<String> {
    let d = chrono::NaiveDate::parse_from_str(date, "%Y-%m-%d")
        .with_context(|| format!("{date:?} is not a YYYY-MM-DD date"))?;
    Ok(d.succ_opt()
        .with_context(|| format!("{date:?} has no next day"))?
        .format("%Y-%m-%d")
        .to_string())
}

/// Whether a span covers any of a window. A sleep stage that begins before midnight covers
/// the first minutes of the next day.
pub fn overlaps((start, end): (i64, i64), (from, to): (i64, i64)) -> bool {
    start < to && end > from
}

/// The day's watch streams: per-minute heart rate, sleep stages, stepped
/// minutes. Each is read on `ts_utc` (half-open; a sleep stage where it
/// [`overlaps`] the day), plus a fallback for rows with only a wall clock in
/// `row.tz`, `home_tz` or the caller's zone (closed). Heart rate is
/// `ROUND(AVG(bpm))`, cast to CHAR as `AVG` gives a DECIMAL.
pub async fn biometrics(
    pool: &MySqlPool,
    user_id: &str,
    start_utc: i64,
    end_utc: i64,
    home_tz: Option<&str>,
    tz: Option<&str>,
) -> Result<Value> {
    let start_dt = utc_seconds_to_datetime_str(start_utc);
    let end_dt = utc_seconds_to_datetime_str(end_utc);
    // The fallback rows are matched on a wall clock, which can sit up to a day
    // either side of the UTC window depending on the zone — so the SQL casts a
    // wider net and the loop below narrows it once the tz is known.
    let day_before = utc_seconds_to_date_str(start_utc - 86_400);
    let day_after = utc_seconds_to_date_str(end_utc + 86_400);
    let resolve_tz = |row_tz: Option<&str>| -> Option<String> {
        row_tz
            .map(str::to_string)
            .or_else(|| home_tz.map(str::to_string))
            .or_else(|| tz.map(str::to_string))
    };

    // ---- heart rate -------------------------------------------------------
    let mut hr: Vec<(i64, f64)> = Vec::new();
    let rows = sqlx::query(
        "SELECT DATE_FORMAT(MIN(ts_utc), '%Y-%m-%d %H:%i:00') AS ts_utc, CAST(ROUND(AVG(bpm)) AS CHAR) AS bpm \
         FROM heart_rate_intraday \
         WHERE user_id = ? AND ts_utc >= ? AND ts_utc < ? \
         GROUP BY DATE_FORMAT(ts_utc, '%Y-%m-%d %H:%i') ORDER BY ts_utc",
    )
    .bind(user_id)
    .bind(&start_dt)
    .bind(&end_dt)
    .fetch_all(pool)
    .await
    .context("reading heart_rate_intraday")?;
    for r in &rows {
        let ts: String = r.try_get("ts_utc").context("hr ts_utc")?;
        hr.push((
            utc_datetime_str_to_seconds(&ts).context("hr ts_utc is not a UTC datetime")?,
            num(r, "bpm")?,
        ));
    }
    let rows = sqlx::query(
        "SELECT DATE_FORMAT(MIN(ts), '%Y-%m-%d %H:%i:00') AS ts, CAST(ROUND(AVG(bpm)) AS CHAR) AS bpm, \
         MAX(tz) AS tz FROM heart_rate_intraday \
         WHERE user_id = ? AND ts >= ? AND ts < ? AND ts_utc IS NULL \
         GROUP BY DATE_FORMAT(ts, '%Y-%m-%d %H:%i')",
    )
    .bind(user_id)
    .bind(&day_before)
    .bind(&day_after)
    .fetch_all(pool)
    .await
    .context("reading heart_rate_intraday (ts_utc IS NULL)")?;
    for r in &rows {
        let raw: String = r.try_get("ts").context("hr fallback ts")?;
        let row_tz: Option<String> = r.try_get("tz").context("hr fallback tz")?;
        let Some(ts) = wall_clock_ts_str(&raw, resolve_tz(row_tz.as_deref()).as_deref()) else {
            continue;
        };
        if ts < start_utc || ts > end_utc {
            continue;
        }
        hr.push((ts, num(r, "bpm")?));
    }
    hr.sort_by_key(|&(ts, _)| ts);

    // ---- sleep stages -----------------------------------------------------
    let mut sleep: Vec<(i64, i64, String)> = Vec::new();
    let rows = sqlx::query(
        "SELECT ts_utc, stage, duration_seconds FROM sleep_stages \
         WHERE user_id = ? AND ts_utc >= ? AND ts_utc < ?",
    )
    .bind(user_id)
    .bind(&day_before)
    .bind(&end_dt)
    .fetch_all(pool)
    .await
    .context("reading sleep_stages")?;
    for r in &rows {
        // The WHERE excludes NULL; the column type does not.
        let Some(ts_utc) = r
            .try_get::<Option<chrono::NaiveDateTime>, _>("ts_utc")
            .context("sleep ts_utc")?
        else {
            continue;
        };
        let start = ts_utc.and_utc().timestamp();
        let end = start + num(r, "duration_seconds")? as i64;
        if overlaps((start, end), (start_utc, end_utc)) {
            sleep.push((start, end, r.try_get("stage").context("stage")?));
        }
    }
    let rows = sqlx::query(
        "SELECT ts, stage, duration_seconds, tz FROM sleep_stages \
         WHERE user_id = ? AND ts >= ? AND ts < ? AND ts_utc IS NULL",
    )
    .bind(user_id)
    .bind(&day_before)
    .bind(&day_after)
    .fetch_all(pool)
    .await
    .context("reading sleep_stages (ts_utc IS NULL)")?;
    for r in &rows {
        let raw: chrono::NaiveDateTime = r.try_get("ts").context("sleep fallback ts")?;
        let row_tz: Option<String> = r.try_get("tz").context("sleep fallback tz")?;
        let text = raw.format("%Y-%m-%d %H:%M:%S").to_string();
        let Some(start) = wall_clock_ts_str(&text, resolve_tz(row_tz.as_deref()).as_deref()) else {
            continue;
        };
        let end = start + num(r, "duration_seconds")? as i64;
        if overlaps((start, end), (start_utc, end_utc)) {
            sleep.push((start, end, r.try_get("stage").context("stage")?));
        }
    }
    sleep.sort_by_key(|&(start, _, _)| start);

    // ---- stepped minutes --------------------------------------------------
    // Only non-zero minutes are stored, so a row is "at least one step here".
    let mut steps: Vec<(i64, f64)> = Vec::new();
    let rows = sqlx::query(
        "SELECT ts_utc, steps FROM steps_intraday WHERE user_id = ? AND ts_utc >= ? AND ts_utc < ?",
    )
    .bind(user_id)
    .bind(&start_dt)
    .bind(&end_dt)
    .fetch_all(pool)
    .await
    .context("reading steps_intraday")?;
    for r in &rows {
        let Some(ts_utc) = r
            .try_get::<Option<chrono::NaiveDateTime>, _>("ts_utc")
            .context("steps ts_utc")?
        else {
            continue;
        };
        steps.push((ts_utc.and_utc().timestamp(), num(r, "steps")?));
    }
    let rows = sqlx::query(
        "SELECT ts, steps, tz FROM steps_intraday \
         WHERE user_id = ? AND ts >= ? AND ts < ? AND ts_utc IS NULL",
    )
    .bind(user_id)
    .bind(&day_before)
    .bind(&day_after)
    .fetch_all(pool)
    .await
    .context("reading steps_intraday (ts_utc IS NULL)")?;
    for r in &rows {
        let raw: chrono::NaiveDateTime = r.try_get("ts").context("steps fallback ts")?;
        let row_tz: Option<String> = r.try_get("tz").context("steps fallback tz")?;
        let text = raw.format("%Y-%m-%d %H:%M:%S").to_string();
        let Some(ts) = wall_clock_ts_str(&text, resolve_tz(row_tz.as_deref()).as_deref()) else {
            continue;
        };
        if ts < start_utc || ts > end_utc {
            continue;
        }
        steps.push((ts, num(r, "steps")?));
    }
    // One minute per instant. A wall clock written under two offsets is two
    // rows (the table keys on `ts`); the stable sort keeps the `ts_utc` row,
    // pushed first, over a zone-less copy that resolves to the same instant.
    steps.sort_by_key(|&(ts, _)| ts);
    steps.dedup_by_key(|&mut (ts, _)| ts);

    Ok(json!({
        "hr": hr.iter().map(|&(ts, bpm)| json!({"ts": ts, "bpm": bpm as i64})).collect::<Vec<_>>(),
        "sleep": sleep.iter()
            .map(|(a, b, st)| json!({"startTs": a, "endTs": b, "stage": st}))
            .collect::<Vec<_>>(),
        "steps": steps.iter()
            .map(|&(ts, n)| json!({"ts": ts, "steps": n as i64}))
            .collect::<Vec<_>>(),
    }))
}

/// A wall clock in a resolved zone as Unix seconds, or `None` when the clock
/// does not parse or no zone resolved; the caller skips the row.
fn wall_clock_ts_str(raw: &str, tz: Option<&str>) -> Option<i64> {
    match tz {
        // No zone: the components are read as UTC.
        None => crate::timezone::parse_wall_clock(raw).map(|d| d.and_utc().timestamp()),
        Some(tz) => crate::timezone::wall_clock_to_unix(raw, tz),
    }
}

/// `YYYY-MM-DD HH:MM:SS` in UTC.
fn utc_seconds_to_datetime_str(unix: i64) -> String {
    chrono::DateTime::from_timestamp(unix, 0)
        .unwrap_or_default()
        .format("%Y-%m-%d %H:%M:%S")
        .to_string()
}

/// `YYYY-MM-DD` in UTC.
fn utc_seconds_to_date_str(unix: i64) -> String {
    chrono::DateTime::from_timestamp(unix, 0)
        .unwrap_or_default()
        .format("%Y-%m-%d")
        .to_string()
}

/// A `YYYY-MM-DD HH:MM:SS` UTC datetime as Unix seconds.
fn utc_datetime_str_to_seconds(s: &str) -> Option<i64> {
    crate::timezone::parse_wall_clock(s).map(|d| d.and_utc().timestamp())
}

/// Where a day with no data was spent, or `null`: the place the previous day
/// ended at, when it is also the next day's dominant place (a multi-day
/// hospital stay). Either side missing, or the two disagreeing, leaves the day
/// blank. Consumed only when the day has no states and no points.
pub async fn empty_day_bracket(pool: &MySqlPool, user_id: &str, date: &str) -> Result<Value> {
    let Some(prev) = empty_day_bracket_place(pool, user_id, date).await? else {
        return Ok(Value::Null);
    };
    bracket_centroid(pool, prev).await
}

/// The place a no-data day is bracketed at (`empty_day_bracket`'s rule), or
/// `None`: the previous day ended there and the next day's dominant place is
/// the same.
pub async fn empty_day_bracket_place(
    pool: &MySqlPool,
    user_id: &str,
    date: &str,
) -> Result<Option<PlaceId>> {
    // `INT UNSIGNED`: sqlx decodes it only as `u64`. No row and a NULL place
    // both mean "unknown".
    let prev: Option<u64> = {
        let row = sqlx::query(
            "SELECT end_of_day_place_id FROM presence_log WHERE user_id = ? AND date = ?",
        )
        .bind(user_id)
        .bind(shift_day(date, -1)?)
        .fetch_optional(pool)
        .await
        .context("reading presence_log for the day before")?;
        match row {
            None => None,
            Some(r) => r.try_get::<Option<u64>, _>("end_of_day_place_id")?,
        }
    };
    let next: Option<u64> = {
        let row = sqlx::query(
            "SELECT dominant_place_id FROM presence_log WHERE user_id = ? AND date = ?",
        )
        .bind(user_id)
        .bind(shift_day(date, 1)?)
        .fetch_optional(pool)
        .await
        .context("reading presence_log for the day after")?;
        match row {
            None => None,
            Some(r) => r.try_get::<Option<u64>, _>("dominant_place_id")?,
        }
    };

    let (Some(prev), Some(next)) = (prev, next) else {
        return Ok(None);
    };
    if prev != next {
        return Ok(None);
    }
    Ok(Some(PlaceId(i64::try_from(prev).context("a place's id")?)))
}

/// The bracket place's centroid, which names the stay; `null` when the place
/// no longer exists.
async fn bracket_centroid(pool: &MySqlPool, prev: PlaceId) -> Result<Value> {
    // DECIMAL, cast to CHAR (see `num`).
    let row = sqlx::query(
        "SELECT CAST(centroid_lat AS CHAR) AS centroid_lat, \
         CAST(centroid_lon AS CHAR) AS centroid_lon FROM focus_places WHERE id = ?",
    )
    .bind(prev.0)
    .fetch_optional(pool)
    .await
    .context("reading the bracket's focus place")?;
    // A bracket at a deleted place is no bracket.
    let Some(row) = row else {
        return Ok(Value::Null);
    };
    Ok(json!({
        "centroidLat": js_num(num(&row, "centroid_lat")?),
        "centroidLon": js_num(num(&row, "centroid_lon")?),
    }))
}

/// `date` shifted by whole days, as `YYYY-MM-DD`: through the calendar, not
/// 86 400 s, so a DST change cannot leave it on the same date.
pub fn shift_day(date: &str, days: i64) -> Result<String> {
    let d = chrono::NaiveDate::parse_from_str(date, "%Y-%m-%d")
        .with_context(|| format!("{date:?} is not a YYYY-MM-DD date"))?;
    Ok((d + chrono::Duration::days(days))
        .format("%Y-%m-%d")
        .to_string())
}

/// The decoder's `places`, from the `knownPlaces` rows: `centroidLat` → `lat`,
/// `totalDwellSec` → `dwell`, `displayName` → `name`. The name is optional (an
/// unmined place); the centroid and dwell are required.
pub fn decode_places(known: Option<&Value>) -> Result<Value> {
    let rows = known
        .and_then(Value::as_array)
        .map_or(&[][..], Vec::as_slice);
    let out = rows
        .iter()
        .map(|r| {
            let f = |k: &str| -> Result<f64> {
                r.get(k)
                    .and_then(Value::as_f64)
                    .with_context(|| format!("a knownPlaces row has no numeric {k}"))
            };
            Ok(json!({
                "id": r.get("id").and_then(Value::as_i64)
                    .context("a knownPlaces row has no id")?,
                "name": r.get("displayName").cloned().unwrap_or(Value::Null),
                "lat": f("centroidLat")?,
                "lon": f("centroidLon")?,
                "hourProfile": r.get("hourProfile").cloned().unwrap_or(Value::Null),
                "dwell": f("totalDwellSec")?,
                "visits": r.get("visitCount").cloned().unwrap_or(Value::Null),
            }))
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(Value::Array(out))
}

/// The default decode window: `n` days ending yesterday, newest first. Never
/// today: at the morning run today is a stub, and a stub stored under the
/// current version would read as a decoded day.
pub fn decode_window(now: chrono::DateTime<chrono::Utc>, days: i64) -> Vec<String> {
    (1..=days)
        .map(|o| {
            (now - chrono::Duration::days(o))
                .format("%Y-%m-%d")
                .to_string()
        })
        .collect()
}

/// The spans of a day's three fix windows, `[from, to)`, which meet at the local
/// day's own ends.
pub struct FixWindows {
    pub prior_evening: (i64, i64),
    pub today: (i64, i64),
    pub morning: (i64, i64),
}

pub fn fix_windows(day: crate::timezone::DayBounds) -> FixWindows {
    const DAY_S: i64 = 86_400;
    FixWindows {
        prior_evening: (day.start_utc - DAY_S, day.start_utc),
        today: (day.start_utc, day.end_utc),
        morning: (day.end_utc, day.end_utc + DAY_S / 2),
    }
}

/// The PhoneTrack half of the inputs: three fix windows and the battery tail.
/// `today` is the local day, `morning` the half day after it and `priorEvening`
/// the whole day before it, since a night is attributed to where the phone last
/// reported. The date's UTC span is an hour off in summer: a ride home after
/// midnight was in neither day. `batteryTail` is the first reading within 18 h
/// after the day, for the chart. PhoneTrack caps a request at 10 000 points.
async fn phonetrack_windows(
    pool: &MySqlPool,
    http: &reqwest::Client,
    base_url: &str,
    user_id: &str,
    bounds: crate::timezone::DayBounds,
) -> Result<(Value, Value)> {
    let pt = crate::nextcloud::phonetrack::PhoneTrack::open(http.clone(), pool, base_url, user_id)
        .await
        .with_context(|| format!("opening PhoneTrack for {user_id}"))?;

    let FixWindows {
        prior_evening,
        today,
        morning,
    } = fix_windows(bounds);
    let tail = (
        bounds.end_utc,
        bounds.end_utc + BATTERY_TAIL_LOOKAHEAD_H * 3600,
    );

    // The four windows are fetched together; each is read back below.
    let pt = &pt;
    let fetch = |(a, b): (i64, i64)| async move {
        pt.fetch_window(pool, a, b)
            .await
            .with_context(|| format!("fetching PhoneTrack fixes for [{a}, {b}]"))
            .map(|f| (a, b, f))
    };
    let windows = tokio::try_join!(
        fetch(today),
        fetch(morning),
        fetch(prior_evening),
        fetch(tail)
    )?;
    let mut fetched = Vec::with_capacity(4);
    for (a, b, f) in [windows.0, windows.1, windows.2, windows.3] {
        // A failed device makes the fixes a subset: a gap is then not stillness.
        if f.failed_devices > 0 {
            tracing::warn!(
                "phonetrack: {} device(s) failed for [{a}, {b}] — these fixes are a SUBSET of the \
                 window, and a gap in them is not evidence of stillness",
                f.failed_devices
            );
        }
        // Likewise a window that hit the point cap and could not be split.
        if f.capped_windows > 0 {
            tracing::warn!(
                "phonetrack: {} window(s) hit the point cap and could not be split for [{a}, {b}] \
                 — these fixes are a SUBSET of the window",
                f.capped_windows
            );
        }
        fetched.push(f.points);
    }
    let after_day = fetched.pop().expect("four windows fetched");
    let prior_evening = fetched.pop().expect("four windows fetched");
    let morning = fetched.pop().expect("four windows fetched");
    let today = fetched.pop().expect("four windows fetched");

    // `after_day` is ascending, so the first battery-bearing fix is the earliest
    // reading after the day end — which is what the chart wants to draw to.
    let battery_tail = after_day.iter().find(|p| p.battery.is_some()).map_or(
        Value::Null,
        |p| json!({"ts": p.ts, "level": js_num(p.battery.unwrap_or_default())}),
    );

    Ok((
        json!({
            "today": fixes_json(&today),
            "morning": fixes_json(&morning),
            "priorEvening": fixes_json(&prior_evening),
        }),
        battery_tail,
    ))
}

/// PhoneTrack fixes in the field order `RawPhonetrackFix` uses.
fn fixes_json(points: &[crate::nextcloud::phonetrack::RawTrackPoint]) -> Value {
    Value::Array(
        points
            .iter()
            .map(|p| {
                json!({
                    "ts": p.ts,
                    "lat": js_num(p.lat),
                    "lon": js_num(p.lon),
                    "altitude": p.altitude.map_or(Value::Null, js_num),
                    "speed": p.speed.map_or(Value::Null, js_num),
                    "accuracy": p.accuracy.map_or(Value::Null, js_num),
                    "battery": p.battery.map_or(Value::Null, js_num),
                })
            })
            .collect(),
    )
}

/// How far past the local day's end the battery tail looks (h).
const BATTERY_TAIL_LOOKAHEAD_H: i64 = 18;

/// The day path's Nextcloud base URL. Distinct from an unset
/// `Config::nextcloud_base_url`, which on the sync path means "skip
/// PhoneTrack": a day always needs its fixes.
pub const DAY_NEXTCLOUD_BASE_URL: &str = "https://dash.xinutec.org";

/// Which day, for whom, in which zone. `display_tz` is the zone the day was
/// lived in and bounds the local day; `home_tz` is only the fallback for
/// segments no fix covers.
#[derive(Debug, Clone, Copy)]
pub struct DayIdentity<'a> {
    pub user_id: &'a str,
    pub date: &'a str,
    pub display_tz: &'a str,
}

/// Every day input, in the fixture's field order: [`load_timed`] without the
/// split.
pub async fn load(
    pool: &MySqlPool,
    http: &reqwest::Client,
    base_url: &str,
    identity: &DayIdentity<'_>,
    bounds: crate::timezone::DayBounds,
    home_tz: Option<&str>,
) -> Result<Value> {
    Ok(load_timed(pool, http, base_url, identity, bounds, home_tz)
        .await?
        .0)
}

/// Every day input, with each read's duration in ms in read order; the route
/// ships them as `timing.load.<read>`.
pub async fn load_timed(
    pool: &MySqlPool,
    http: &reqwest::Client,
    base_url: &str,
    identity: &DayIdentity<'_>,
    bounds: crate::timezone::DayBounds,
    home_tz: Option<&str>,
) -> Result<(Value, Vec<(&'static str, u64)>)> {
    let DayIdentity {
        user_id,
        date,
        display_tz,
    } = *identity;
    let (start_utc, end_utc) = (bounds.start_utc, bounds.end_utc);
    let mut split: Vec<(&'static str, u64)> = Vec::new();
    let mut t = std::time::Instant::now();
    let mut lap = |name: &'static str, split: &mut Vec<(&'static str, u64)>| {
        split.push((name, t.elapsed().as_millis() as u64));
        t = std::time::Instant::now();
    };
    let (phonetrack, battery_tail) =
        phonetrack_windows(pool, http, base_url, user_id, bounds).await?;
    lap("phonetrack", &mut split);
    let mut m = Map::new();
    m.insert(
        "identity".into(),
        json!({"userId": user_id, "date": date, "displayTz": display_tz}),
    );
    m.insert(
        "dayBefore".into(),
        day_before(pool, user_id, date, &phonetrack["priorEvening"]).await?,
    );
    m.insert("phonetrack".into(), phonetrack);
    m.insert("batteryTail".into(), battery_tail);
    m.insert(
        "knownPlaces".into(),
        known_places(pool, user_id, start_utc, end_utc).await?,
    );
    lap("knownPlaces", &mut split);
    let mut biom = biometrics(pool, user_id, start_utc, end_utc, home_tz, home_tz).await?;
    lap("biometrics", &mut split);
    if let Some(o) = biom.as_object_mut() {
        o.insert("stepsThrough".into(), steps_through(pool, user_id).await?);
        lap("stepsThrough", &mut split);
    }
    m.insert("biometrics".into(), biom);
    m.insert(
        "motionLog".into(),
        motion_log(pool, user_id, start_utc, end_utc).await?,
    );
    lap("motionLog", &mut split);
    m.insert(
        "modeBiometrics".into(),
        mode_biometrics(pool, user_id).await?,
    );
    lap("modeBiometrics", &mut split);
    m.insert("hsmmDecode".into(), hsmm_decode(pool, user_id, date).await?);
    lap("hsmmDecode", &mut split);
    m.insert("railRouteCache".into(), rail_route_cache(pool).await?);
    lap("railRouteCache", &mut split);
    m.insert("busRouteCache".into(), bus_route_cache(pool, date).await?);
    lap("busRouteCache", &mut split);
    m.insert("railStopsCache".into(), rail_stops_cache(pool).await?);
    lap("railStopsCache", &mut split);
    // `home_tz` is defaulted here, once; the default only covers segments no
    // fix places.
    m.insert(
        "homeTz".into(),
        Value::String(
            home_tz
                .unwrap_or(crate::sync_state::DEFAULT_HOME_TZ)
                .to_string(),
        ),
    );
    m.insert(
        "sleepWindows".into(),
        sleep_windows(pool, user_id, date).await?,
    );
    lap("sleepWindows", &mut split);
    m.insert(
        "emptyDayBracket".into(),
        empty_day_bracket(pool, user_id, date).await?,
    );
    lap("emptyDayBracket", &mut split);
    m.insert(
        "venueHabits".into(),
        venue_habits(pool, user_id, start_utc, end_utc).await?,
    );
    lap("venueHabits", &mut split);
    Ok((Value::Object(m), split))
}
