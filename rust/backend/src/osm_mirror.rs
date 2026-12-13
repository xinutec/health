//! The OSM mirror's write half: the Overpass fetch filling `osm_lines`,
//! `osm_points` and `osm_coverage` ([`crate::mirror_source`] reads).
//!
//! The tag filters, bucket precedence and WKT shapes match the rows already in
//! the mirror: a mirror half-filled by two definitions of `highway` is worse
//! than one half-empty. It runs in the drain beside the pod
//! ([`crate::fetch_drain`]), with no request waiting and its own memory, so the
//! box is sized to the question ([`half_width_for`]).

use anyhow::{Context, Result, bail};
use serde_json::{Map, Value};
use sqlx::MySqlPool;

/// One degree of latitude (m): the mirror's constant, not the Kalman filter's
/// `111_320`. It decides coverage; `Verified.Geo.OsmCoverage.METERS_PER_DEG_LAT`
/// is its authority.
const METERS_PER_DEG_LAT: f64 = 111_000.0;

fn meters_per_deg_lon(lat: f64) -> f64 {
    METERS_PER_DEG_LAT * lat.to_radians().cos()
}

/// A fetched bounding box, in degrees.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Bbox {
    pub min_lat: f64,
    pub max_lat: f64,
    pub min_lon: f64,
    pub max_lon: f64,
}

/// The default coverage-box half-width — 5 km, so one fetch covers a
/// neighbourhood rather than a few hundred metres of travel.
pub const DEFAULT_HALF_WIDTH_M: f64 = 5000.0;

/// The smallest building half-width: footprints are dense (a 10 km box is
/// millions), so a building fetch starts small; see [`half_width_for`].
pub const BUILDING_HALF_WIDTH_M: f64 = 500.0;

/// The largest box any one question may provoke, per bucket. A larger question
/// is refused, not under-fetched: coverage is "the disc lies inside one box", so
/// a short fetch leaves the question uncovered and re-asked forever. The walk
/// disc measured up to 1832 m (p95 940 m); nothing else exceeded 800 m.
pub const MAX_HALF_WIDTH_M: f64 = 20_000.0;
pub const MAX_BUILDING_HALF_WIDTH_M: f64 = 2_500.0;

/// How wide a box to fetch for a question of this radius in this bucket.
///
/// ⚠ The box grows with the radius. A fixed half-width could never satisfy a
/// larger question, and the drain would re-queue it forever against a two-slot
/// public endpoint. `MARGIN` absorbs the coverage gate's own degree conversion.
pub fn half_width_for(bucket: &str, radius_m: f64) -> Result<f64> {
    const MARGIN: f64 = 1.10;
    let (floor_m, cap_m) = if bucket == "building" {
        (BUILDING_HALF_WIDTH_M, MAX_BUILDING_HALF_WIDTH_M)
    } else {
        (DEFAULT_HALF_WIDTH_M, MAX_HALF_WIDTH_M)
    };
    let want = (radius_m * MARGIN).max(floor_m);
    if want > cap_m {
        bail!(
            "a {bucket} question of radius {radius_m:.0} m needs a {want:.0} m half-width, \
             past the {cap_m:.0} m cap — fetching less would leave the question uncovered \
             and re-queued on every fold"
        );
    }
    Ok(want)
}

/// The box to fetch when `(lat, lon)` is uncovered: centred on the point,
/// extending `half_width_m` metres in each cardinal direction.
#[must_use]
pub fn fetch_bbox_around(lat: f64, lon: f64, half_width_m: f64) -> Bbox {
    let d_lat = half_width_m / METERS_PER_DEG_LAT;
    let d_lon = half_width_m / meters_per_deg_lon(lat);
    Bbox {
        min_lat: lat - d_lat,
        max_lat: lat + d_lat,
        min_lon: lon - d_lon,
        max_lon: lon + d_lon,
    }
}

/// One tag filter of a bucket: an element kind, a key, the values it must hold
/// (any, when `None`), and whether the element must be named. The Overpass query
/// renders these ([`TagFilter::render`]) and the extract reader matches them
/// ([`TagFilter::matches`]), so the two cannot disagree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TagFilter {
    /// `node` or `way`.
    pub kind: &'static str,
    pub key: String,
    pub values: Option<Vec<String>>,
    pub named: bool,
}

impl TagFilter {
    fn any(kind: &'static str, key: &str) -> Self {
        TagFilter {
            kind,
            key: key.to_string(),
            values: None,
            named: false,
        }
    }

    fn one_of(kind: &'static str, key: &str, values: &[&str]) -> Self {
        TagFilter {
            kind,
            key: key.to_string(),
            values: Some(values.iter().map(|v| (*v).to_string()).collect()),
            named: false,
        }
    }

    /// The Overpass QL selector, without its bbox.
    #[must_use]
    pub fn render(&self) -> String {
        let mut out = format!("{}[\"{}\"", self.kind, self.key);
        if let Some(vs) = &self.values {
            out.push_str(&format!("~\"^({})$\"", vs.join("|")));
        }
        out.push(']');
        if self.named {
            out.push_str("[\"name\"]");
        }
        out
    }

    /// Does an element of `kind` with `tag` (a lookup) pass this filter?
    pub fn matches<'a>(&self, kind: &str, tag: impl Fn(&str) -> Option<&'a str>) -> bool {
        kind == self.kind
            && tag(&self.key).is_some_and(|v| {
                self.values
                    .as_ref()
                    .is_none_or(|vs| vs.iter().any(|x| x == v))
            })
            && (!self.named || tag("name").is_some())
    }
}

/// The tag filters per bucket. A bucket is an OSM tag namespace, not a geometry
/// kind, so one fetch can write both tables (`railway`: stations and lines). The
/// landmark bucket also takes named features with a
/// [`crate::lean::venue_tags`] tag.
pub fn tag_filters(
    feature_type: &str,
    venue_tags: &[(String, Vec<String>)],
) -> Option<Vec<TagFilter>> {
    use TagFilter as F;
    Some(match feature_type {
        "railway" => vec![
            F::one_of(
                "node",
                "railway",
                &["station", "subway_entrance", "halt", "stop", "tram_stop"],
            ),
            F::one_of(
                "way",
                "railway",
                &["rail", "subway", "light_rail", "tram", "narrow_gauge"],
            ),
        ],
        "highway" => vec![F::one_of(
            "way",
            "highway",
            &[
                "motorway",
                "trunk",
                "primary",
                "secondary",
                "tertiary",
                "motorway_link",
                "trunk_link",
                "primary_link",
                "secondary_link",
                "tertiary_link",
                "residential",
                "living_street",
                "service",
                "unclassified",
                "footway",
                "cycleway",
                "path",
                "pedestrian",
                "steps",
                "bridleway",
                "track",
            ],
        )],
        "aeroway" => vec![F::any("node", "aeroway"), F::any("way", "aeroway")],
        "waterway" => vec![F::any("way", "waterway")],
        "transit_stop" => vec![F::one_of(
            "node",
            "highway",
            &["bus_stop", "traffic_signals"],
        )],
        "landmark" => {
            let mut fs: Vec<TagFilter> = ["node", "way"]
                .into_iter()
                .flat_map(|k| {
                    ["amenity", "shop", "tourism", "leisure"]
                        .into_iter()
                        .map(move |key| F::any(k, key))
                })
                .collect();
            for (key, values) in venue_tags.iter().filter(|(_, vs)| !vs.is_empty()) {
                for kind in ["node", "way"] {
                    fs.push(TagFilter {
                        kind,
                        key: key.clone(),
                        values: Some(values.clone()),
                        named: true,
                    });
                }
            }
            fs
        }
        "building" => vec![F::any("way", "building")],
        _ => return None,
    })
}

/// Every bucket this module can fetch. The drain walks them in this order.
pub const BUCKETS: [&str; 7] = [
    "highway",
    "railway",
    "landmark",
    "transit_stop",
    "building",
    "waterway",
    "aeroway",
];

/// The Overpass query body for one bucket over a box. Overpass's bbox is
/// `(south, west, north, east)`, the opposite of WKT's `(lon, lat)`. The landmark
/// fetch also asks for named features with [`crate::lean::venue_tags`].
pub fn overpass_query(
    feature_type: &str,
    bbox: &Bbox,
    venue_tags: &[(String, Vec<String>)],
) -> Result<String> {
    let Some(filters) = tag_filters(feature_type, venue_tags) else {
        bail!("no Overpass filter is defined for feature_type={feature_type}");
    };
    let filters: Vec<String> = filters.iter().map(TagFilter::render).collect();
    let b = format!(
        "{},{},{},{}",
        bbox.min_lat, bbox.min_lon, bbox.max_lat, bbox.max_lon
    );
    let stanzas = filters
        .iter()
        .map(|f| format!("  {f}({b});"))
        .collect::<Vec<_>>()
        .join("\n");
    Ok(format!(
        "[out:json][timeout:25];\n(\n{stanzas}\n);\nout tags geom;"
    ))
}

/// Tag precedence for the bucket a fetched element lands in: the first match
/// wins, so a way tagged `highway` and `railway` is rail (the rarer signal), and a
/// plain building is `building` only after every venue tag missed.
const FEATURE_TYPE_RULES: [(&str, &str); 7] = [
    ("aeroway", "aeroway"),
    ("railway", "railway"),
    ("highway", "highway"),
    ("waterway", "waterway"),
    ("amenity", "landmark"),
    ("shop", "landmark"),
    ("tourism", "landmark"),
];

/// The rest of the precedence list. Split only because a fixed-size array is
/// clearer than a slice here and `leisure`/`building` are the two that need the
/// comment above to be read first.
const FEATURE_TYPE_RULES_TAIL: [(&str, &str); 2] =
    [("leisure", "landmark"), ("building", "building")];

/// Highway-tagged nodes that are furniture rather than road, in their own
/// bucket: dwelling at bus stops is a bus, at signals any road vehicle.
const TRANSIT_STOP_HIGHWAY_SUBTYPES: [&str; 2] = ["bus_stop", "traffic_signals"];

/// An OSM element's id: its own type, so it cannot be passed where another
/// number is meant. Unique only together with the element's type.
#[derive(
    Debug,
    Clone,
    Copy,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    Hash,
    sqlx::Type,
    serde::Serialize,
    serde::Deserialize,
)]
#[sqlx(transparent)]
pub struct OsmId(pub i64);

impl std::fmt::Display for OsmId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

/// One parsed OSM element, ready for `osm_points` or `osm_lines`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Feature {
    pub osm_id: OsmId,
    pub osm_type: String,
    pub feature_type: String,
    pub subtype: Option<String>,
    pub name: Option<String>,
    pub tags_json: String,
    /// `POINT(lon lat)` or `LINESTRING(lon lat, …)`.
    pub geom_wkt: String,
}

impl Feature {
    /// Which table this row belongs in. A node is a point, a way is a line.
    #[must_use]
    pub fn is_point(&self) -> bool {
        self.osm_type == "node"
    }
}

/// One Overpass element, typed: as a `Value` tree a dense box's answer is over
/// ten times its body. An absent or `null` field drops the element; a field of
/// the wrong type fails the whole answer.
#[derive(Debug, Default, serde::Deserialize)]
pub struct Element {
    #[serde(rename = "type")]
    pub kind: Option<String>,
    pub id: Option<OsmId>,
    pub lat: Option<f64>,
    pub lon: Option<f64>,
    /// Insertion order, as `tags_json` has always been written.
    #[serde(default)]
    pub tags: Map<String, Value>,
    pub geometry: Option<Vec<Option<LatLon>>>,
}

/// One vertex of a way's `geometry`.
#[derive(Debug, serde::Deserialize)]
pub struct LatLon {
    pub lat: f64,
    pub lon: f64,
}

/// Translate one Overpass element, or `None` without a bucketed tag or usable
/// geometry. Relations are dropped (neither table holds one). A named feature
/// with a [`crate::lean::venue_tags`] tag and no venue tag is a landmark (a
/// hotel mapped as the building alone, a beach).
#[must_use]
pub fn parse_element(el: &Element, venue_tags: &[(String, Vec<String>)]) -> Option<Feature> {
    let kind = el.kind.as_deref()?;
    let id = el.id?;
    let tags = &el.tags;
    let tag = |k: &str| tags.get(k).and_then(Value::as_str);

    // Furniture first: these carry `highway=` and must not land in the road
    // bucket. Nodes only — a way tagged `highway=bus_stop` is not a stop.
    let (feature_type, subtype) = if kind == "node"
        && tag("highway").is_some_and(|h| TRANSIT_STOP_HIGHWAY_SUBTYPES.contains(&h))
    {
        ("transit_stop", tag("highway"))
    } else {
        let hit = FEATURE_TYPE_RULES
            .iter()
            .chain(FEATURE_TYPE_RULES_TAIL.iter())
            .find(|(t, _)| tag(t).is_some());
        // A venue rule that spoke keeps the element (a shop with a footprint is
        // the shop); otherwise a named feature with a venue tag is a landmark,
        // and that is the only way a `natural=` element is kept at all.
        let spoke = hit.is_some_and(|(_, ft)| *ft == "landmark");
        let venue = tag("name").and(
            venue_tags
                .iter()
                .find(|(k, vs)| tag(k).is_some_and(|v| vs.iter().any(|x| x == v))),
        );
        match (spoke, venue, hit) {
            (false, Some((k, _)), _) => ("landmark", tag(k)),
            (_, _, Some(h)) => (h.1, tag(h.0)),
            (_, _, None) => return None,
        }
    };

    let geom_wkt = match kind {
        "node" => {
            let (lat, lon) = (el.lat?, el.lon?);
            format!("POINT({lon} {lat})")
        }
        "way" => {
            let pts = el.geometry.as_deref()?;
            // A single-vertex way is dropped, not stored: `LINESTRING` with one
            // point is invalid and MariaDB rejects the whole 500-row batch.
            if pts.len() < 2 {
                return None;
            }
            let coords = pts
                .iter()
                .map(|p| p.as_ref().map(|p| format!("{} {}", p.lon, p.lat)))
                .collect::<Option<Vec<_>>>()?
                .join(",");
            format!("LINESTRING({coords})")
        }
        _ => return None,
    };

    Some(Feature {
        osm_id: id,
        osm_type: kind.to_string(),
        feature_type: feature_type.to_string(),
        subtype: subtype.map(str::to_string),
        // `ref` is the fallback, and it is what names a motorway: the A41 has
        // no `name`. Dropping it would leave every trunk road anonymous.
        name: tag("name").or_else(|| tag("ref")).map(str::to_string),
        tags_json: serde_json::to_string(tags).ok()?,
        geom_wkt,
    })
}

/// Every feature in one Overpass answer.
pub fn features_from_body(
    body: &str,
    venue_tags: &[(String, Vec<String>)],
) -> Result<Vec<Feature>> {
    Ok(crate::overpass::elements_as::<Element>(body)?
        .iter()
        .filter_map(|el| parse_element(el, venue_tags))
        .collect())
}

/// How many of an answer's elements lie wholly outside `bbox` (with a metre's
/// slack): none in an answer to the question asked of that box, since a way is
/// returned only where it enters it. A relayed answer (`osm_relay`) is checked
/// so, as one to a different question is not taken for this box's.
pub fn elements_off_box(body: &str, bbox: &Bbox) -> Result<usize> {
    let slack = 1.0 / METERS_PER_DEG_LAT;
    let inside = |lat: f64, lon: f64| {
        lat >= bbox.min_lat - slack
            && lat <= bbox.max_lat + slack
            && lon >= bbox.min_lon - slack * 2.0
            && lon <= bbox.max_lon + slack * 2.0
    };
    Ok(crate::overpass::elements_as::<Element>(body)?
        .iter()
        .filter(|el| {
            let point = el.lat.zip(el.lon).is_some_and(|(la, lo)| inside(la, lo));
            let line = el
                .geometry
                .as_ref()
                .is_some_and(|g| g.iter().flatten().any(|p| inside(p.lat, p.lon)));
            !point && !line
        })
        .count())
}

/// How many rows go into one INSERT.
const UPSERT_BATCH: usize = 500;

/// Bulk-upsert features into one geometry table, returning rows written. On a
/// duplicate key `feature_type` follows the parse, so a re-fetch under a changed
/// rule moves the row. Written out per table for `DL-SQLX-SCHEMA-TRUTH`.
pub async fn upsert_features(pool: &MySqlPool, features: &[Feature]) -> Result<u64> {
    let mut written = 0;
    for chunk in features.chunks(UPSERT_BATCH) {
        let (points, lines): (Vec<_>, Vec<_>) = chunk.iter().partition(|f| f.is_point());
        written += upsert_points(pool, &points).await?;
        written += upsert_lines(pool, &lines).await?;
    }
    Ok(written)
}

/// The `(?, ?, ?, ?, ?, ?, ST_GeomFromText(?, 4326))` tuples for `n` rows.
fn value_tuples(n: usize) -> String {
    std::iter::repeat_n("(?, ?, ?, ?, ?, ?, ST_GeomFromText(?, 4326))", n)
        .collect::<Vec<_>>()
        .join(", ")
}

/// Bind one feature's seven columns, in the order [`value_tuples`] writes them.
fn bind_feature<'q>(
    q: sqlx::query::Query<'q, sqlx::MySql, sqlx::mysql::MySqlArguments>,
    f: &'q Feature,
) -> sqlx::query::Query<'q, sqlx::MySql, sqlx::mysql::MySqlArguments> {
    q.bind(f.osm_id)
        .bind(&f.osm_type)
        .bind(&f.feature_type)
        .bind(&f.subtype)
        .bind(&f.name)
        .bind(&f.tags_json)
        .bind(&f.geom_wkt)
}

async fn upsert_points(pool: &MySqlPool, features: &[&Feature]) -> Result<u64> {
    if features.is_empty() {
        return Ok(0);
    }
    let sql = format!(
        "INSERT INTO osm_points (osm_id, osm_type, feature_type, subtype, name, tags_json, geom) \
         VALUES {} ON DUPLICATE KEY UPDATE feature_type = VALUES(feature_type), \
         subtype = VALUES(subtype), name = VALUES(name), \
         tags_json = VALUES(tags_json), geom = VALUES(geom)",
        value_tuples(features.len())
    );
    // ⚠ `AssertSqlSafe`: audited — the only interpolation is the fixed
    // `(?, …)` tuple run, whose length comes from `features.len()`. Every
    // value is bound.
    let mut q = sqlx::query(sqlx::AssertSqlSafe(sql));
    for f in features {
        q = bind_feature(q, f);
    }
    let out = q.execute(pool).await.context("upserting osm_points")?;
    Ok(out.rows_affected())
}

async fn upsert_lines(pool: &MySqlPool, features: &[&Feature]) -> Result<u64> {
    if features.is_empty() {
        return Ok(0);
    }
    let sql = format!(
        "INSERT INTO osm_lines (osm_id, osm_type, feature_type, subtype, name, tags_json, geom) \
         VALUES {} ON DUPLICATE KEY UPDATE feature_type = VALUES(feature_type), \
         subtype = VALUES(subtype), name = VALUES(name), \
         tags_json = VALUES(tags_json), geom = VALUES(geom)",
        value_tuples(features.len())
    );
    // `AssertSqlSafe`: see [`upsert_points`].
    let mut q = sqlx::query(sqlx::AssertSqlSafe(sql));
    for f in features {
        q = bind_feature(q, f);
    }
    let out = q.execute(pool).await.context("upserting osm_lines")?;
    Ok(out.rows_affected())
}

/// Record that a box was fetched for a bucket, under `vocab` where keyed
/// ([`vocab_for`]). Written after the rows: written first, a crash mid-insert
/// would look like a fetched area with no roads.
pub async fn record_coverage(
    pool: &MySqlPool,
    feature_type: &str,
    bbox: &Bbox,
    vocab: Option<&str>,
) -> Result<()> {
    sqlx::query(
        "INSERT INTO osm_coverage (min_lat, max_lat, min_lon, max_lon, feature_type, vocab) \
         VALUES (?, ?, ?, ?, ?, ?)",
    )
    .bind(bbox.min_lat)
    .bind(bbox.max_lat)
    .bind(bbox.min_lon)
    .bind(bbox.max_lon)
    .bind(feature_type)
    .bind(vocab)
    .execute(pool)
    .await
    .context("recording an osm_coverage box")?;
    Ok(())
}

/// The queue's key vocabulary, from the crate that owns the queue. Re-exported
/// so this module reads as one thing: the drain below is its only other caller.
pub use crate::fetch_queue::{parse_queue_key, queue_key, queue_kind};

/// The bucket a queue `kind` names, or `None` when it is not one of ours.
#[must_use]
pub fn bucket_of(kind: &str) -> Option<&str> {
    let b = kind.strip_prefix("osm_")?;
    BUCKETS.contains(&b).then_some(b)
}

/// The bucket whose boxes depend on the venue-tag vocabulary.
pub const VOCAB_BUCKET: &str = "landmark";

/// Bumped when what a landmark fetch files changes without the tag list
/// changing, so boxes filed the old way stop counting. 2: `feature_type`
/// follows the parse on a duplicate key.
pub const FILING_VERSION: u8 = 2;

/// A short stable name for a venue-tag vocabulary: 64-bit FNV-1a of the tags in
/// served order, 16 hex digits. Part of a landmark box's identity: a box fetched
/// under an older vocabulary lacks its features, and the gate cannot tell that
/// from "there are none", so it does not count under the new one.
#[must_use]
pub fn venue_vocab(venue_tags: &[(String, Vec<String>)]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut eat = |b: &[u8]| {
        for &x in b {
            h ^= u64::from(x);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
    };
    eat(&[FILING_VERSION]);
    for (k, vs) in venue_tags {
        eat(k.as_bytes());
        eat(b"=");
        for v in vs {
            eat(v.as_bytes());
            eat(b",");
        }
        eat(b";");
    }
    format!("{h:016x}")
}

/// The vocabulary a bucket's boxes are read and written under: the venue
/// vocabulary for [`VOCAB_BUCKET`], none for every other bucket.
#[must_use]
pub fn vocab_for<'a>(bucket: &str, venue_vocab: &'a str) -> Option<&'a str> {
    match bucket {
        VOCAB_BUCKET => Some(venue_vocab),
        ROAD_BUCKET => Some(ROAD_VOCAB),
        _ => None,
    }
}

/// The road bucket, whose boxes carry the road filter's version ([`ROAD_VOCAB`]).
pub const ROAD_BUCKET: &str = "highway";

/// The road filter's version, bumped with [`tag_filters`]`("highway")`. 2: the
/// link roads, living streets, steps and bridleways (none were fetched before:
/// a drive through an interchange had no ramp to follow).
pub const ROAD_VOCAB: &str = "roads-2";

/// Whether a box filed under an older vocabulary is read while its refresh is
/// due, rather than declined. A road box holds every road its filter asked for,
/// so reading it loses nothing a new one would not add; a landmark box under an
/// older venue vocabulary lacks whole kinds of place, and "none here" read from
/// it would be a claim.
#[must_use]
pub fn superseded_box_is_held(bucket: &str) -> bool {
    bucket == ROAD_BUCKET
}

/// The boxes of `bucket` filed under another vocabulary than `vocab`, as the
/// questions that refresh each one: its centre, and the radius that asks for a
/// box of the same size again ([`half_width_for`]). Queued as refreshes, they
/// wait behind every question a day needs (`fetch_queue::record_refresh`).
pub async fn superseded_questions(
    pool: &MySqlPool,
    bucket: &str,
    vocab: &str,
) -> Result<Vec<(f64, f64, f64)>> {
    use sqlx::Row;
    let rows = sqlx::query(
        "SELECT CAST(min_lat AS CHAR) AS min_lat, CAST(max_lat AS CHAR) AS max_lat, \
            CAST(min_lon AS CHAR) AS min_lon, CAST(max_lon AS CHAR) AS max_lon \
         FROM osm_coverage WHERE feature_type = ? AND (vocab IS NULL OR vocab <> ?)",
    )
    .bind(bucket)
    .bind(vocab)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading superseded osm_coverage for {bucket}"))?;
    rows.iter()
        .map(|r| {
            let f = |name: &str| -> Result<f64> {
                Ok(r.try_get::<String, _>(name)?.trim().parse::<f64>()?)
            };
            let (la0, la1, lo0, lo1) = (f("min_lat")?, f("max_lat")?, f("min_lon")?, f("max_lon")?);
            let lat = f64::midpoint(la0, la1);
            let lon = f64::midpoint(lo0, lo1);
            // The box's half-width as fetched, less the margin `half_width_for`
            // adds back; a metre under, so the refetch is never the larger.
            let half_m = ((la1 - la0) / 2.0 * METERS_PER_DEG_LAT)
                .min((lo1 - lo0) / 2.0 * meters_per_deg_lon(lat));
            Ok((lat, lon, (half_m / 1.10 - 1.0).max(1.0)))
        })
        .collect()
}

/// Every coverage box for one bucket, so a drain asks the serving path's gate.
/// With `vocab`, a box filed under another counts as expired where
/// [`superseded_box_is_held`] (read, and its refresh due) and not at all
/// elsewhere. DECIMAL(9,6) columns are cast to CHAR and parsed (sqlx will not
/// decode them as `f64`).
pub async fn coverage_rows(
    pool: &MySqlPool,
    feature_type: &str,
    vocab: Option<&str>,
) -> Result<Vec<crate::lean::CoverageRow>> {
    use sqlx::Row;
    let rows = sqlx::query(
        "SELECT CAST(min_lat AS CHAR) AS min_lat, CAST(max_lat AS CHAR) AS max_lat, \
            CAST(min_lon AS CHAR) AS min_lon, CAST(max_lon AS CHAR) AS max_lon, \
            CAST(UNIX_TIMESTAMP(fetched_at) AS SIGNED) AS fetched_s, vocab \
         FROM osm_coverage WHERE feature_type = ? AND (? IS NULL OR vocab = ? OR ?)",
    )
    .bind(feature_type)
    .bind(vocab)
    .bind(vocab)
    .bind(superseded_box_is_held(feature_type))
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading osm_coverage for {feature_type}"))?;
    rows.iter()
        .map(|r| {
            let f = |name: &str| -> Result<f64> {
                r.try_get::<String, _>(name)
                    .with_context(|| format!("osm_coverage.{name} is not a string"))?
                    .trim()
                    .parse::<f64>()
                    .with_context(|| format!("osm_coverage.{name} does not parse"))
            };
            Ok(crate::lean::CoverageRow {
                min_lat: f("min_lat")?,
                max_lat: f("max_lat")?,
                min_lon: f("min_lon")?,
                max_lon: f("max_lon")?,
                // A row with no fetch time is fresh, not stale — see
                // `decideCoverage`. Mapping it to 0 re-fetches the whole mirror.
                // A superseded box (kept only where it is held) is as old as
                // can be: read, and refreshed.
                fetched_at: if vocab.is_some_and(|v| {
                    r.try_get::<Option<String>, _>("vocab")
                        .ok()
                        .flatten()
                        .as_deref()
                        != Some(v)
                }) {
                    Some(0)
                } else {
                    r.try_get::<Option<i64>, _>("fetched_s")?.map(|s| s * 1000)
                },
            })
        })
        .collect()
}
