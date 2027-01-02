//! A train ride's route on rails, and the fill that draws a route first
//! ridden today.
//!
//! A train leg is drawn on rails when its `<board> → <alight>[ · <line>]` label
//! has a `rail_route_cache` row. The nightly `refresh-rail-routes` pools three
//! weeks of rides per label; a label first ridden today would draw raw all day.
//! So a fold offers such a leg ([`offer`]), a background worker snaps it from
//! the day's fixes ([`geometry`]), and the next fold draws it on rails.
//!
//! * The nightly row wins: the fill only inserts where none exists.
//! * An older day nobody opens is filled by the nightly job too, a few a night
//!   ([`older_days`]): a label a new decoder version gave it, or one whose rails
//!   the mirror lacked, would else draw raw on its first look.
//! * One snap at a time, through the fold slot, over no more rails than the
//!   server has room for ([`FILL_WAYS_MAX`]): a longer route is the nightly job's.
//! * A refusal is remembered for [`REFUSED_FOR`], or every fold would retry it.
//!
//! Only the serving process fills ([`start`]), so a measurement never writes
//! the cache.

use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use chrono::NaiveDate;
use serde_json::Value;
use sqlx::MySqlPool;

use crate::head::Fix;
use crate::lean::FillCandidate;

/// How far (m) round a train run's fixes and stations its rails are read, wide
/// enough for fixes that scatter off the track.
pub const RAIL_CORRIDOR_MARGIN_M: f64 = 1500.0;
/// The corridor read's row limit.
pub const RAIL_CORRIDOR_LINE_LIMIT: i64 = 12000;
/// The most rail ways the fill reads. The server answers beside it, and the 23,000 between
/// Paris and London took more memory than it has; a city's routes read up to 4,000, and
/// 8,000 are some 160 MB.
pub const FILL_WAYS_MAX: usize = 6000;
/// How long a label the snap refused is left raw before it is tried again.
pub const REFUSED_FOR: Duration = Duration::from_secs(6 * 60 * 60);

/// How many nights the days older than the nightly window share ([`older_days`]).
pub const OLDER_DAY_EVERY: i64 = 14;

/// The stored days before `from` whose turn is `tonight`, the newest first: each once in
/// [`OLDER_DAY_EVERY`] nights.
pub async fn older_days(
    pool: &MySqlPool,
    user_id: &str,
    from: NaiveDate,
    tonight: NaiveDate,
) -> Result<Vec<String>> {
    sqlx::query_scalar(
        "SELECT CAST(date AS CHAR) FROM decoded_days WHERE user_id = ? AND date < ? \
         AND MOD(DATEDIFF(?, date), ?) = 0 ORDER BY date DESC",
    )
    .bind(user_id)
    .bind(from)
    .bind(tonight)
    .bind(OLDER_DAY_EVERY)
    .fetch_all(pool)
    .await
    .context("listing the older days whose turn it is")
}

/// A train ride of a computed day: its label, its time, and the fixes inside it.
pub struct Ride {
    pub key: String,
    pub start_ts: f64,
    pub end_ts: f64,
    pub fixes: Vec<Fix>,
}

/// A computed day's train rides (`routes::velocity::compute`), one without a fix too: it is
/// drawn by its stations. Of the cleaned fixes, not the Kalman `points`: its
/// constant-velocity model overshoots a curve at speed (median 43-94 m off the line, p90 to
/// 343 m, on 300 km/h rides).
pub fn rides_of(day: &Value) -> Vec<Ride> {
    let list = |k: &str| {
        day.get(k)
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
    };
    let fixes: Vec<Fix> = list("rawFixes")
        .iter()
        .filter_map(|p| {
            Some(Fix {
                ts: p.get("ts")?.as_i64()?,
                lat: p.get("lat")?.as_f64()?,
                lon: p.get("lon")?.as_f64()?,
                accuracy: p.get("accuracy").and_then(Value::as_f64),
            })
        })
        .collect();
    list("segments")
        .iter()
        .filter_map(|seg| {
            // `refinedMode`, else `mode`.
            let text = |k: &str| seg.get(k).and_then(Value::as_str);
            (text("refinedMode").or_else(|| text("mode")) == Some("train")).then_some(())?;
            let (start_ts, end_ts) = (seg.get("startTs")?.as_f64()?, seg.get("endTs")?.as_f64()?);
            Some(Ride {
                key: text("wayName")?.to_string(),
                start_ts,
                end_ts,
                fixes: fixes
                    .iter()
                    .filter(|f| (start_ts..=end_ts).contains(&(f.ts as f64)))
                    .copied()
                    .collect(),
            })
        })
        .collect()
}

/// `LINESTRING(lon lat, …)` → `[[latBits, lonBits], …]`, the form the rail
/// modes read. The axis swap is `mirror_source::parse_linestring_wkt`'s.
pub fn line_bits(wkt: &str) -> Vec<Value> {
    crate::mirror_source::parse_linestring_wkt(wkt)
        .into_iter()
        .map(|(lat, lon)| {
            serde_json::json!([
                crate::fold_payload::bits(lat),
                crate::fold_payload::bits(lon)
            ])
        })
        .collect()
}

/// `POINT(lon lat)` → `(lat, lon)`. ⚠ WKT is `lon lat`; swapped, no station
/// ever resolves.
pub fn parse_point_wkt(wkt: &str) -> Option<(f64, f64)> {
    let inner = wkt
        .trim()
        .strip_prefix("POINT(")
        .and_then(|s| s.strip_suffix(')'))?;
    let mut it = inner.split_whitespace();
    let lon: f64 = it.next()?.parse().ok()?;
    let lat: f64 = it.next()?.parse().ok()?;
    Some((lat, lon))
}

/// The widest band (m) a corridor box reaches either side of a stretch, which
/// keeps a read box under the mirror's cap
/// ([`crate::osm_mirror::MAX_HALF_WIDTH_M`]).
pub const RAIL_CORRIDOR_MAX_M: f64 = 18_000.0;

/// How far either side of a stretch between two fixes its rails are read: half
/// its length and [`RAIL_CORRIDOR_MARGIN_M`], up to [`RAIL_CORRIDOR_MAX_M`]. A
/// line that turns no more than a right angle between the two fixes stays in
/// the circle over the stretch, and lines do turn that much (one measured runs
/// 3.1 km aside of a 6.1 km stretch).
#[must_use]
pub fn band_for(stretch_m: f64) -> f64 {
    (stretch_m / 2.0 + RAIL_CORRIDOR_MARGIN_M).min(RAIL_CORRIDOR_MAX_M)
}

fn meters(a: (f64, f64), b: (f64, f64)) -> f64 {
    let k = ((a.0 + b.0) / 2.0).to_radians().cos();
    ((b.0 - a.0) * 111_320.0).hypot((b.1 - a.1) * 111_320.0 * k)
}

/// The corridor of each ride, as boxes `(lat, lon, half_width_m)`: one round
/// the middle of every stretch between consecutive points, its band
/// ([`band_for`]) holding the whole stretch, or overlapping ones all along a
/// stretch too long for that. A ride is its points in time order.
#[must_use]
pub fn corridor_boxes(rides: &[Vec<(f64, f64)>]) -> Vec<(f64, f64, f64)> {
    let mut out = Vec::new();
    for ride in rides {
        if let [only] = ride.as_slice() {
            out.push((only.0, only.1, RAIL_CORRIDOR_MARGIN_M));
        }
        for w in ride.windows(2) {
            let (a, b) = (w[0], w[1]);
            let len = meters(a, b);
            let h = band_for(len);
            let at = |t: f64| (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, h);
            if h < RAIL_CORRIDOR_MAX_M {
                out.push(at(0.5));
            } else {
                // Centres at most 1.5 h apart: boxes 2 h wide overlap.
                let n = (len / (1.5 * h)).ceil() as usize;
                out.extend((0..=n).map(|k| at(k as f64 / n as f64)));
            }
        }
    }
    out
}

/// A track cut in two at its middle point, which both parts hold, so no stretch
/// between two points is lost. `None` for a single stretch.
#[must_use]
pub fn halves<T>(track: &[T]) -> Option<(&[T], &[T])> {
    let mid = track.len() / 2;
    (track.len() > 2).then(|| (&track[..=mid], &track[mid..]))
}

/// The two stations a ride label `<board> → <alight>[ · <line>]` names
/// (`Verified.Geo.RailAbsorbers.parseRailWayName`).
#[must_use]
pub fn stations_of(key: &str) -> Option<(&str, &str)> {
    let (board, rest) = key.split_once(" → ")?;
    Some((
        board,
        rest.split_once(" · ").map_or(rest, |(alight, _)| alight),
    ))
}

/// Each ride from its boarding station to its alighting one: its fixes can
/// start well after the one and end well before the other (two fixes on a tube
/// ride), and its rails run from station to station. Of the places a station's
/// name has, the one nearest that end of the ride; a name the mirror lacks adds
/// nothing. A ride without a fix, all of it under ground, is its two stations,
/// where their names lie closest together.
#[must_use]
pub fn station_to_station(
    rides: &[Vec<(f64, f64)>],
    boards: &[(f64, f64)],
    alights: &[(f64, f64)],
) -> Vec<Vec<(f64, f64)>> {
    let nearest = |places: &[(f64, f64)], end: Option<&(f64, f64)>| {
        let end = *end?;
        places
            .iter()
            .copied()
            .min_by(|a, b| meters(*a, end).total_cmp(&meters(*b, end)))
    };
    let closest = || {
        boards
            .iter()
            .flat_map(|b| alights.iter().map(|a| (*b, *a)))
            .min_by(|x, y| meters(x.0, x.1).total_cmp(&meters(y.0, y.1)))
    };
    rides
        .iter()
        .map(|r| {
            if r.is_empty() {
                return closest().map_or_else(Vec::new, |(b, a)| vec![b, a]);
            }
            nearest(boards, r.first())
                .into_iter()
                .chain(r.iter().copied())
                .chain(nearest(alights, r.last()))
                .collect()
        })
        .collect()
}

/// Where the mirror has a station of this exact name.
async fn stations_named(pool: &MySqlPool, name: &str) -> Result<Vec<(f64, f64)>> {
    let rows: Vec<String> = sqlx::query_scalar(
        "SELECT ST_AsText(geom) FROM osm_points WHERE feature_type = 'railway' \
           AND subtype IN ('station','halt','stop') AND name = ?",
    )
    .bind(name)
    .fetch_all(pool)
    .await
    .with_context(|| format!("looking up the station {name}"))?;
    Ok(rows.iter().filter_map(|w| parse_point_wkt(w)).collect())
}

/// A box of half-width `h` metres round a point, as WKT.
fn box_wkt(lat: f64, lon: f64, h: f64) -> String {
    let d_lat = h / 111_320.0;
    let d_lon = h / (111_320.0 * lat.to_radians().cos());
    let (s, n, w, e) = (lat - d_lat, lat + d_lat, lon - d_lon, lon + d_lon);
    format!("POLYGON(({w} {s},{e} {s},{e} {n},{w} {n},{w} {s}))")
}

/// The rail network along some rides of one route, snapped: corridor-weighted
/// first, then, if the key names a line, between the stations over that line's
/// ways (Lean's `snapTrainSegmentOnLine` filters the same list). The network is
/// read along each ride's corridor ([`corridor_boxes`]), not one box round all
/// of them: on a long ride that box held half a country and its row cap kept an
/// arbitrary part of it. A ride may be without a fix: its line's rails are
/// enough. `None` leaves it raw.
pub async fn geometry(
    pool: &MySqlPool,
    key: &str,
    start_ts: f64,
    end_ts: f64,
    rides: &[Vec<(f64, f64)>],
) -> Result<Option<Vec<Value>>> {
    let fixes: Vec<(f64, f64)> = rides.iter().flatten().copied().collect();
    let net = network(pool, key, rides, FILL_WAYS_MAX).await?;
    if net.too_long {
        tracing::info!(key, "a long rail route, left to the nightly job");
        return Ok(None);
    }
    crate::fetch_queue::record_all(pool, &net.wanted()).await;
    // The snap is seconds of Lean on a blocking pipe: off the async threads.
    let key = key.to_string();
    tokio::task::spawn_blocking(move || snap(&key, start_ts, end_ts, &net, &fixes))
        .await
        .context("the rail snap task")?
}

/// The rail network along some rides' corridors ([`corridor_boxes`]): the
/// mirror's railway ways and stations, as the rail modes read them.
pub struct Network {
    pub lines: Vec<Value>,
    pub stations: Vec<Value>,
    /// The boxes the mirror does not hold: here a line can have a hole that is
    /// not on the ground.
    pub missing: Vec<(f64, f64, f64)>,
    /// It takes more ways than it may: the rest is not read.
    pub too_long: bool,
}

impl Network {
    /// The missing boxes as map questions for the queue `extract-osm` answers.
    #[must_use]
    pub fn wanted(&self) -> Vec<(String, String, bool)> {
        self.missing
            .iter()
            .map(|(lat, lon, h)| {
                (
                    crate::osm_mirror::queue_kind(RAIL_BUCKET),
                    crate::osm_mirror::queue_key(*lat, *lon, radius_of(*h)),
                    false,
                )
            })
            .collect()
    }
}

/// The mirror's bucket of rails and stations.
const RAIL_BUCKET: &str = "railway";

/// The search radius whose box is `h` either side
/// ([`crate::osm_mirror::half_width_for`]).
fn radius_of(h: f64) -> f64 {
    h / 1.1
}

/// Those of `boxes` the mirror holds no fetched box round, expired or not.
async fn not_held(pool: &MySqlPool, boxes: Vec<(f64, f64, f64)>) -> Result<Vec<(f64, f64, f64)>> {
    let held = crate::osm_mirror::coverage_rows(pool, RAIL_BUCKET, None).await?;
    let now_ms = chrono::Utc::now().timestamp_millis();
    // A Lean round trip a box, on a blocking pipe: off the async threads.
    tokio::task::spawn_blocking(move || {
        let mut out = Vec::new();
        for (lat, lon, h) in boxes {
            // Only a box holding the centre can hold the disc round it.
            let round: Vec<crate::lean::CoverageRow> = held
                .iter()
                .filter(|c| {
                    (c.min_lat..=c.max_lat).contains(&lat) && (c.min_lon..=c.max_lon).contains(&lon)
                })
                .copied()
                .collect();
            if round.is_empty()
                || !crate::lean::osm_coverage(lat, lon, radius_of(h), &round, now_ms, false)?.held
            {
                out.push((lat, lon, h));
            }
        }
        Ok(out)
    })
    .await
    .context("the rail coverage task")?
}

/// Read the [`Network`] along `rides`' corridors, from station to station of
/// their label `key` ([`station_to_station`]), up to `most` ways.
pub async fn network(
    pool: &MySqlPool,
    key: &str,
    rides: &[Vec<(f64, f64)>],
    most: usize,
) -> Result<Network> {
    use sqlx::Row as _;
    let (boards, alights) = match stations_of(key) {
        Some((board, alight)) => (
            stations_named(pool, board).await?,
            stations_named(pool, alight).await?,
        ),
        None => (Vec::new(), Vec::new()),
    };
    let boxes = corridor_boxes(&station_to_station(rides, &boards, &alights));
    let mut lines: Vec<Value> = Vec::new();
    let mut stations: Vec<Value> = Vec::new();
    let mut seen_lines: HashSet<i64> = HashSet::new();
    let mut seen_stations: HashSet<i64> = HashSet::new();
    let mut truncated = 0usize;
    for &(lat, lon, h) in &boxes {
        let poly = box_wkt(lat, lon, h);
        // `feature_type = 'railway'`, the mirror's bucket. `subtype` carries the
        // OSM value (rail, subway, station, …); filtering on subtype here would
        // drop the ways `isRailSubtype` is meant to judge.
        let line_rows = sqlx::query(
            "SELECT osm_id, name, subtype, ST_AsText(geom) AS wkt FROM osm_lines \
             WHERE feature_type = 'railway' \
               AND MBRIntersects(geom, ST_GeomFromText(?, 4326)) LIMIT ?",
        )
        .bind(&poly)
        .bind(RAIL_CORRIDOR_LINE_LIMIT)
        .fetch_all(pool)
        .await
        .context("querying the rail corridor")?;
        if line_rows.len() as i64 >= RAIL_CORRIDOR_LINE_LIMIT {
            truncated += 1;
        }
        for r in &line_rows {
            if !seen_lines.insert(r.try_get("osm_id")?) {
                continue;
            }
            let wkt: String = r.try_get("wkt")?;
            let coords = line_bits(&wkt);
            if coords.len() < 2 {
                continue;
            }
            lines.push(serde_json::json!({
                "name": r.try_get::<Option<String>, _>("name")?,
                "subtype": r.try_get::<Option<String>, _>("subtype")?,
                "coords": coords,
            }));
        }
        drop(line_rows);
        if lines.len() > most {
            return Ok(Network {
                lines,
                stations,
                missing: Vec::new(),
                too_long: true,
            });
        }

        let station_rows = sqlx::query(
            "SELECT osm_id, name, subtype, ST_AsText(geom) AS wkt FROM osm_points \
             WHERE feature_type = 'railway' \
               AND subtype IN ('station','halt','stop','subway_entrance','tram_stop') \
               AND MBRIntersects(geom, ST_GeomFromText(?, 4326))",
        )
        .bind(&poly)
        .fetch_all(pool)
        .await
        .context("querying rail stations")?;
        for r in &station_rows {
            if !seen_stations.insert(r.try_get("osm_id")?) {
                continue;
            }
            let wkt: String = r.try_get("wkt")?;
            let Some((lat, lon)) = parse_point_wkt(&wkt) else {
                continue;
            };
            stations.push(serde_json::json!({
                "name": r.try_get::<Option<String>, _>("name")?,
                "subtype": r.try_get::<Option<String>, _>("subtype")?,
                "latBits": crate::fold_payload::bits(lat),
                "lonBits": crate::fold_payload::bits(lon),
            }));
        }
    }
    if truncated > 0 {
        // Loud: a box past the cap holds an arbitrary part of its rails.
        tracing::warn!(key, truncated, "rail corridor boxes hit the row cap");
    }

    let missing = not_held(pool, boxes).await?;
    Ok(Network {
        lines,
        stations,
        missing,
        too_long: false,
    })
}

/// The route between the key's two stations, weighted to follow the pooled
/// `fixes` (`RailSnap`): over the named line's own rails, then over any. Where
/// two lines' stations share a name, a route over any rails sets off on the
/// other line and loops back. `None` leaves it raw.
fn snap(
    key: &str,
    start_ts: f64,
    end_ts: f64,
    net: &Network,
    fixes: &[(f64, f64)],
) -> Result<Option<Vec<Value>>> {
    for on_line in [true, false] {
        if let Some(path) = crate::lean::rail_snap(
            key,
            start_ts,
            end_ts,
            &net.lines,
            &net.stations,
            fixes,
            on_line,
        )? {
            return Ok(Some(path));
        }
    }
    Ok(None)
}

/// A route's evidence: every ride on its label, and the rail network along
/// them. What the nightly job works from, and what its `--dump` keeps for the
/// rail corpus to replay.
pub struct Route {
    /// The `<board> → <alight>[ · <line>]` label, the cache key.
    pub key: String,
    /// One ride's window. The cache keeps no times, so any ride's will do for
    /// the snap's interpolation.
    pub start_ts: f64,
    pub end_ts: f64,
    /// Each ride's cleaned fixes, in time order.
    pub rides: Vec<Vec<Fix>>,
    pub net: Network,
}

/// A route's track, or none, and how it was found.
pub struct Track {
    pub geom: Option<Vec<Value>>,
    /// The ride it was matched from, by its place in [`Route::rides`]; `None`
    /// for a track snapped between the stations.
    pub ride: Option<usize>,
    /// Why each fuller ride was not matched.
    pub refused: Vec<String>,
}

impl Route {
    /// Every ride's fixes, pooled.
    #[must_use]
    pub fn fixes(&self) -> Vec<(f64, f64)> {
        self.rides
            .iter()
            .flatten()
            .map(|f| (f.lat, f.lon))
            .collect()
    }

    /// The route's track, from station to station: its fullest ride the network
    /// carries whole, matched by likelihood (each fix weighs where the track
    /// goes), else the pooled fixes snapped between its two stations. Seconds of
    /// Lean on a blocking pipe: call it off the async threads.
    pub fn track(&self) -> Result<Track> {
        let m =
            crate::lean::rail_match(&self.key, &self.net.lines, &self.net.stations, &self.rides)?;
        let (ride, geom) = match m.matched {
            Some((ride, geom)) => (Some(ride), Some(geom)),
            None => (
                None,
                snap(
                    &self.key,
                    self.start_ts,
                    self.end_ts,
                    &self.net,
                    &self.fixes(),
                )?,
            ),
        };
        Ok(Track {
            geom: geom.filter(|g| g.len() >= 2),
            ride,
            refused: m.refused,
        })
    }

    /// How far (m) a point is from the station of this name, by its nearest
    /// stop, entrance or building; `None` where the map has none.
    #[must_use]
    pub fn from_station_m(&self, name: &str, at: (f64, f64)) -> Option<f64> {
        let coord =
            |x: Option<&Value>| -> Option<f64> { Some(f64::from_bits(x?.as_str()?.parse().ok()?)) };
        self.net
            .stations
            .iter()
            .filter(|s| s.get("name").and_then(Value::as_str) == Some(name))
            .filter_map(|s| Some((coord(s.get("latBits"))?, coord(s.get("lonBits"))?)))
            .map(|s| meters(s, at))
            .min_by(f64::total_cmp)
    }

    /// How far (m) a track's two ends lie from the stations the label names. One
    /// that falls short of a station shows less than he rode.
    #[must_use]
    pub fn short_of_m(&self, track: &[Value]) -> Option<(f64, f64)> {
        let (board, alight) = stations_of(&self.key)?;
        let at = |p: Option<&Value>| -> Option<(f64, f64)> {
            Some((p?.get("lat")?.as_f64()?, p?.get("lon")?.as_f64()?))
        };
        Some((
            self.from_station_m(board, at(track.first())?)?,
            self.from_station_m(alight, at(track.last())?)?,
        ))
    }

    /// ⚠ Real location data: for the golden repo or scratch, never this repo.
    #[must_use]
    pub fn to_json(&self) -> Value {
        use crate::fold_payload::bits;
        let ride = |r: &Vec<Fix>| -> Vec<Value> {
            r.iter()
                .map(|f| serde_json::json!([f.ts, bits(f.lat), bits(f.lon), f.accuracy.map(bits)]))
                .collect()
        };
        serde_json::json!({
            "key": self.key,
            "startTs": self.start_ts,
            "endTs": self.end_ts,
            "rides": self.rides.iter().map(ride).collect::<Vec<_>>(),
            "lines": self.net.lines,
            "stations": self.net.stations,
        })
    }

    /// [`Route::to_json`] read back.
    // dev-lint: allow-test-only how the rail gate reads the routes `to_json` wrote
    pub fn from_json(v: &Value) -> Result<Self> {
        let list = |k: &str| {
            v.get(k)
                .and_then(Value::as_array)
                .with_context(|| format!("a rail route without `{k}`"))
        };
        let num = |k: &str| {
            v.get(k)
                .and_then(Value::as_f64)
                .with_context(|| format!("a rail route without `{k}`"))
        };
        let coord =
            |x: Option<&Value>| -> Option<f64> { Some(f64::from_bits(x?.as_str()?.parse().ok()?)) };
        let fix = |f: &Value| {
            Some(Fix {
                ts: f.get(0)?.as_i64()?,
                lat: coord(f.get(1))?,
                lon: coord(f.get(2))?,
                accuracy: coord(f.get(3)),
            })
        };
        Ok(Self {
            key: v
                .get("key")
                .and_then(Value::as_str)
                .context("a rail route without `key`")?
                .to_string(),
            start_ts: num("startTs")?,
            end_ts: num("endTs")?,
            rides: list("rides")?
                .iter()
                .map(|r| r.as_array()?.iter().map(fix).collect::<Option<Vec<Fix>>>())
                .collect::<Option<Vec<_>>>()
                .context("a rail route's ride does not read")?,
            net: Network {
                lines: list("lines")?.clone(),
                stations: list("stations")?.clone(),
                missing: Vec::new(),
                too_long: false,
            },
        })
    }
}

/// A track's length and its longest step (km, haversine), so a chord shows in
/// the rail job's log. Read only there.
#[must_use]
pub fn length_and_longest_km(path: &[Value]) -> (f64, f64) {
    let pts: Vec<(f64, f64)> = path
        .iter()
        .filter_map(|p| Some((p.get("lat")?.as_f64()?, p.get("lon")?.as_f64()?)))
        .collect();
    let hav = |a: (f64, f64), b: (f64, f64)| {
        let (la1, la2) = (a.0.to_radians(), b.0.to_radians());
        let h = ((la2 - la1) / 2.0).sin().powi(2)
            + la1.cos() * la2.cos() * ((b.1 - a.1).to_radians() / 2.0).sin().powi(2);
        2.0 * 6371.0 * h.sqrt().asin()
    };
    pts.windows(2)
        .map(|w| hav(w[0], w[1]))
        .fold((0.0, 0.0), |(sum, top), d| (sum + d, f64::max(top, d)))
}

/// The median over `fixes` of each one's distance (m) to the polyline `path`
/// (`{lat, lon}` points, as the cache stores them): how well a line explains
/// a ride. A fix past either end of the line is one at a station, and counts
/// only where none lies alongside. Read only for the rail job's log and test.
#[must_use]
pub fn median_distance_m(path: &[Value], fixes: &[(f64, f64)]) -> Option<f64> {
    let pts: Vec<(f64, f64)> = path
        .iter()
        .filter_map(|p| Some((p.get("lat")?.as_f64()?, p.get("lon")?.as_f64()?)))
        .collect();
    if pts.len() < 2 || fixes.is_empty() {
        return None;
    }
    // How far, and where on the segment.
    let seg = |p: (f64, f64), a: (f64, f64), b: (f64, f64)| {
        let k = p.0.to_radians().cos();
        let xy = |q: (f64, f64)| ((q.1 - p.1) * 111_320.0 * k, (q.0 - p.0) * 111_320.0);
        let (ax, ay) = xy(a);
        let (bx, by) = xy(b);
        let (dx, dy) = (bx - ax, by - ay);
        let l = dx * dx + dy * dy;
        let t = if l == 0.0 {
            0.0
        } else {
            (-(ax * dx + ay * dy) / l).clamp(0.0, 1.0)
        };
        ((ax + t * dx).hypot(ay + t * dy), t)
    };
    let last = pts.len() - 2;
    let near: Vec<(f64, bool)> = fixes
        .iter()
        .filter_map(|f| {
            let (i, (d, t)) = pts
                .windows(2)
                .map(|w| seg(*f, w[0], w[1]))
                .enumerate()
                .min_by(|a, b| a.1.0.total_cmp(&b.1.0))?;
            Some((d, (i == 0 && t == 0.0) || (i == last && t == 1.0)))
        })
        .collect();
    let past_all = near.iter().all(|&(_, past)| past);
    let mut ds: Vec<f64> = near
        .iter()
        .filter(|&&(_, past)| past_all || !past)
        .map(|&(d, _)| d)
        .collect();
    ds.sort_by(f64::total_cmp);
    ds.get(ds.len() / 2).copied()
}

/// Which offered labels the fill takes: not one already queued or being
/// snapped (a second fold of the day offers the same leg while the first
/// waits), and not one refused less than [`REFUSED_FOR`] ago.
#[derive(Default)]
pub struct Admission {
    pending: HashSet<String>,
    refused: HashMap<String, Instant>,
}

impl Admission {
    /// Take `key` now? Taking it marks it pending.
    pub fn admit(&mut self, key: &str, now: Instant) -> bool {
        if self
            .refused
            .get(key)
            .is_some_and(|at| now.saturating_duration_since(*at) < REFUSED_FOR)
        {
            return false;
        }
        self.pending.insert(key.to_string())
    }

    /// `key` is done; `refused` when it was left raw or failed.
    pub fn finish(&mut self, key: &str, refused: bool, now: Instant) {
        self.pending.remove(key);
        if refused {
            self.refused.insert(key.to_string(), now);
        } else {
            self.refused.remove(key);
        }
    }
}

/// The fill's queue and its admission.
struct Fill {
    tx: tokio::sync::mpsc::UnboundedSender<FillCandidate>,
    admission: Mutex<Admission>,
}

static FILL: OnceLock<Fill> = OnceLock::new();

/// Start the fill's worker. Called once, where the server starts.
pub fn start(pool: MySqlPool) {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<FillCandidate>();
    if FILL
        .set(Fill {
            tx,
            admission: Mutex::new(Admission::default()),
        })
        .is_err()
    {
        return;
    }
    tokio::spawn(async move {
        while let Some(c) = rx.recv().await {
            let t0 = Instant::now();
            let outcome = {
                let _slot = crate::routes::velocity::fold_slot().await;
                let outcome = fill_one(&pool, &c).await;
                // Before the slot goes: the next fold needs the pod's memory.
                crate::lean_worker::drop_idle();
                crate::fold::trim_heap().await;
                outcome
            };
            let refused = match outcome {
                Ok(Some(points)) => {
                    tracing::info!(
                        key = %c.key,
                        points,
                        ms = t0.elapsed().as_millis() as u64,
                        "rail route filled"
                    );
                    false
                }
                Ok(None) => {
                    tracing::info!(key = %c.key, fixes = c.fixes.len(), "rail route refused, left raw");
                    true
                }
                Err(e) => {
                    tracing::warn!(key = %c.key, error = %format!("{e:#}"), "rail route fill failed");
                    true
                }
            };
            let fill = FILL.get().expect("set before the worker started");
            lock(&fill.admission).finish(&c.key, refused, Instant::now());
        }
    });
}

/// Queue the legs a fold found with no route. A no-op until [`start`].
pub fn offer(candidates: Vec<FillCandidate>) {
    let Some(fill) = FILL.get() else {
        return;
    };
    let now = Instant::now();
    for c in candidates {
        if !lock(&fill.admission).admit(&c.key, now) {
            continue;
        }
        let key = c.key.clone();
        if fill.tx.send(c).is_err() {
            lock(&fill.admission).finish(&key, false, now);
        }
    }
}

/// Snap one label and insert it where no row exists; the points written, or
/// `None` when the snap refused.
async fn fill_one(pool: &MySqlPool, c: &FillCandidate) -> Result<Option<usize>> {
    let fixes: Vec<(f64, f64)> = c
        .fixes
        .iter()
        .filter_map(|(la, lo)| {
            Some((
                f64::from_bits(la.parse().ok()?),
                f64::from_bits(lo.parse().ok()?),
            ))
        })
        .collect();
    // The day's legs on this key, pooled in order: one ride's corridor, whose
    // stretch from one leg's end to the next's start runs along the route.
    let Some(geom) = geometry(
        pool,
        &c.key,
        c.start_ts as f64,
        c.end_ts as f64,
        std::slice::from_ref(&fixes),
    )
    .await?
    else {
        return Ok(None);
    };
    if geom.len() < 2 {
        return Ok(None);
    }
    // Not `INSERT IGNORE`: that also swallows a key too long for the column,
    // truncating it into a row no leg's label ever matches.
    sqlx::query(
        "INSERT INTO rail_route_cache (route_key, geometry_json) VALUES (?, ?) \
         ON DUPLICATE KEY UPDATE route_key = route_key",
    )
    .bind(&c.key)
    .bind(serde_json::to_string(&geom)?)
    .execute(pool)
    .await
    .with_context(|| format!("inserting rail route {}", c.key))?;
    Ok(Some(geom.len()))
}

/// A poisoned lock still holds a usable admission: each update is one set or
/// map operation, so a panic cannot leave one half-written.
fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}
