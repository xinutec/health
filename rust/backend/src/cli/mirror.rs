//! The OSM mirror and geocode fetchers: `fetch-osm`, `fetch-geocodes`, and the
//! tile plan behind them.

use super::init_tracing;
use super::session::*;
use anyhow::{Context, Result};
use backend::db;

/// The recent focus places' coordinates, for the region clustering.
///
/// ⚠ `centroid_lat`/`centroid_lon` are DECIMAL, so they must be cast to CHAR and
/// parsed: sqlx refuses them as `f64`, and with a defaulting decode every place
/// read as 0.0 while the check printed OK.
pub(crate) async fn mirror_focus_points(pool: &sqlx::MySqlPool) -> Result<Vec<(f64, f64)>> {
    let cutoff = chrono::Utc::now().timestamp() - MIRROR_RECENT_DAYS * 86_400;
    let rows = sqlx::query(
        "SELECT CAST(centroid_lat AS CHAR) AS lat, CAST(centroid_lon AS CHAR) AS lon \
         FROM focus_places WHERE last_seen_ts >= ?",
    )
    .bind(cutoff)
    .fetch_all(pool)
    .await
    .context("reading recent focus places")?;
    rows.iter()
        .map(|r| {
            use sqlx::Row;
            let lat: String = r.try_get("lat").context("focus_places.centroid_lat")?;
            let lon: String = r.try_get("lon").context("focus_places.centroid_lon")?;
            Ok((
                lat.parse::<f64>()
                    .with_context(|| format!("centroid_lat {lat:?} is not a number"))?,
                lon.parse::<f64>()
                    .with_context(|| format!("centroid_lon {lon:?} is not a number"))?,
            ))
        })
        .collect()
}

/// How long a tile key must go unrefreshed before a run retires its rows. The
/// grid moves with the mined places (a shifted bbox renames every tile), and the
/// per-tile `DELETE` names only current keys. A planned tile is queued every
/// night until it answers, so thirty days of silence means orphaned, not
/// unlucky; a region may also come back when mining restores it.
pub(crate) const ORPHAN_RETIRE_DAYS: i64 = 30;

/// How old a tile's last answer must be before a run queues it again: stations
/// and routes change a few times a year, so a week asks for about a seventh of
/// the area each night.
pub(crate) const REFRESH_DAYS: i64 = 7;

/// How old a tile's last answer must be to count as stale — two missed
/// refreshes, which is what `Verified.Geo.OsmMirrorRefresh` judges the area on.
pub(crate) const STALE_DAYS: i64 = 14;

/// How long ago each tile last answered (s), by key; absent if never. Aged in SQL
/// against `NOW()`, the clock that wrote `refreshed_at`, so the zone cancels.
async fn tile_ages(
    pool: &sqlx::MySqlPool,
    mode: &str,
) -> Result<std::collections::BTreeMap<String, i64>> {
    let rows: Vec<(String, i64)> = sqlx::query_as(
        "SELECT tile_key, TIMESTAMPDIFF(SECOND, refreshed_at, NOW()) \
         FROM osm_mirror_tile WHERE mode = ?",
    )
    .bind(mode)
    .fetch_all(pool)
    .await
    .with_context(|| format!("reading the {mode} mirror's tile ages"))?;
    Ok(rows.into_iter().collect())
}

const DAY_S: i64 = 86_400;

/// The planned tiles a run should queue: those that never answered, and those
/// last answered more than [`REFRESH_DAYS`] ago.
pub(crate) async fn due_tiles(
    pool: &sqlx::MySqlPool,
    mode: &str,
    plan: &backend::lean::MirrorPlan,
) -> Result<Vec<backend::lean::MirrorTile>> {
    let ages = tile_ages(pool, mode).await?;
    Ok(plan
        .tiles
        .iter()
        .filter(|t| {
            ages.get(&backend::lean::tile_key(t))
                .is_none_or(|age| *age >= REFRESH_DAYS * DAY_S)
        })
        .cloned()
        .collect())
}

/// How many planned tiles have not answered in [`STALE_DAYS`] days.
pub(crate) async fn stale_tiles(
    pool: &sqlx::MySqlPool,
    mode: &str,
    plan: &backend::lean::MirrorPlan,
) -> Result<usize> {
    let ages = tile_ages(pool, mode).await?;
    Ok(plan
        .tiles
        .iter()
        .filter(|t| {
            ages.get(&backend::lean::tile_key(t))
                .is_none_or(|age| *age >= STALE_DAYS * DAY_S)
        })
        .count())
}

/// Plan the mirror: recent focus places → home metro → tiles.
///
/// `None` means there is nothing to mirror, which is a clean exit.
pub(crate) async fn mirror_plan(
    pool: &sqlx::MySqlPool,
) -> Result<Option<backend::lean::MirrorPlan>> {
    let points = mirror_focus_points(pool).await?;
    if points.is_empty() {
        eprintln!("No recent focus places — nothing to mirror.");
        return Ok(None);
    }
    let plan = backend::lean::mirror_region(
        &points,
        MIRROR_REGION_GAP_KM,
        MIRROR_TILE_DEG,
        MIRROR_MARGIN_M,
    )?;
    let Some(plan) = plan else {
        eprintln!("No recent focus places — nothing to mirror.");
        return Ok(None);
    };
    eprintln!(
        "Recent focus places: {} in {} region(s); mirroring the home region",
        plan.place_count, plan.region_count
    );
    eprintln!(
        "Mirroring across {} tiles of bbox {:.3},{:.3}→{:.3},{:.3}",
        plan.tiles.len(),
        plan.bbox.min_lat,
        plan.bbox.min_lon,
        plan.bbox.max_lat,
        plan.bbox.max_lon
    );
    Ok(Some(plan))
}

/// `backend fetch-geocodes`: the Nominatim half of the queue, by hand. The
/// same drain the watch runs (`backend::fetch_drain`); this prints its census
/// and its tally.
pub(crate) async fn fetch_geocodes(dry_run: bool, limit: i64) -> Result<()> {
    init_tracing();
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    backend::schema::migrate(&pool).await?;
    print_queue_census(&pool).await?;

    let client = backend::http::client()?;
    let d = backend::fetch_drain::drain_geocodes(&pool, &client, limit, dry_run).await?;
    if dry_run {
        println!("--dry-run: nothing fetched, nothing written");
    } else {
        println!(
            "fetched {} · {} empty (cached as such) · {} failed",
            d.fetched, d.empty, d.failed
        );
    }
    pool.close().await;
    Ok(())
}

/// `backend fetch-osm`: the Overpass half of the queue, by hand. The same
/// drain the watch runs (`backend::fetch_drain`); this prints its census and
/// its tally.
pub(crate) async fn fetch_osm(dry_run: bool, limit: i64, only: Option<&str>) -> Result<()> {
    init_tracing();
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    backend::schema::migrate(&pool).await?;
    print_queue_census(&pool).await?;

    let client = backend::http::client()?;
    let venue_tags = backend::lean::venue_tags()?;
    let d =
        backend::fetch_drain::drain_osm(&pool, &client, &venue_tags, limit, only, dry_run).await?;
    if dry_run {
        println!("--dry-run: nothing fetched, nothing written");
    } else {
        println!(
            "fetched {} box(es), {} row(s) · {} key(s) already covered · {} failed · {} refused",
            d.fetched, d.rows_written, d.covered_already, d.failed, d.refused
        );
    }
    pool.close().await;
    Ok(())
}

/// `backend refresh-superseded --bucket B`: queue a refresh of every box of `B`
/// filed under an older vocabulary than the current one.
pub(crate) async fn refresh_superseded(bucket: &str, dry_run: bool) -> Result<()> {
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    let venue = backend::osm_mirror::venue_vocab(&backend::lean::venue_tags()?);
    let Some(vocab) = backend::osm_mirror::vocab_for(bucket, &venue) else {
        anyhow::bail!("the {bucket} bucket's boxes carry no vocabulary");
    };
    let questions = backend::osm_mirror::superseded_questions(&pool, bucket, vocab).await?;
    println!(
        "{} {bucket} box(es) filed under another vocabulary than {vocab}",
        questions.len()
    );
    if !dry_run {
        let kind = backend::osm_mirror::queue_kind(bucket);
        for (lat, lon, radius_m) in &questions {
            let key = backend::osm_mirror::queue_key(*lat, *lon, *radius_m);
            backend::fetch_queue::record_refresh(&pool, &kind, &key).await;
        }
        println!("queued as refreshes");
    }
    pool.close().await;
    Ok(())
}

/// `backend relay-fetch`: the device relay (`backend::osm_relay`) driven from
/// this host: lease a question, ask Overpass as a device would, post the
/// gzipped answer, read it in. Stops at `limit` questions, when none is due, or
/// at the first question Overpass does not answer.
pub(crate) async fn relay_fetch(limit: u32) -> Result<()> {
    use std::io::Write;
    init_tracing();
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    backend::schema::migrate(&pool).await?;
    let venue_tags = backend::lean::venue_tags()?;
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_millis(
            backend::overpass::MIRROR_TIMEOUT_MS,
        ))
        .build()
        .context("building the HTTP client")?;
    let (mut answered, mut failed) = (0u32, 0u32);
    for _ in 0..limit {
        let Some(lease) = backend::osm_relay::lease(&pool, &venue_tags).await? else {
            println!("nothing due");
            break;
        };
        let url = lease.urls.first().context("a lease with no Overpass URL")?;
        let sent = client
            .post(url)
            .header("User-Agent", backend::overpass::USER_AGENT)
            .form(&[("data", lease.query.as_str())])
            .send()
            .await;
        let got = match sent {
            Ok(r) if r.status().is_success() => r.text().await.map_err(anyhow::Error::from),
            Ok(r) => Err(anyhow::anyhow!("HTTP {}", r.status())),
            Err(e) => Err(e.into()),
        };
        match got {
            Ok(body) => {
                let mut gz =
                    flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
                gz.write_all(body.as_bytes())?;
                let packed = gz.finish()?;
                backend::osm_relay::answer(&pool, lease.id, &packed).await?;
                answered += 1;
            }
            Err(e) => {
                backend::osm_relay::failed(&pool, lease.id, &format!("{e:#}")).await?;
                failed += 1;
                break;
            }
        }
    }
    let mut tally = backend::osm_relay::Ingested::default();
    loop {
        let d = backend::osm_relay::ingest(&pool, &venue_tags, 2).await?;
        if d.fetched == 0 && d.failed == 0 {
            tally.expired += d.expired;
            break;
        }
        tally.fetched += d.fetched;
        tally.rows_written += d.rows_written;
        tally.failed += d.failed;
        tally.expired += d.expired;
    }
    println!(
        "asked {answered} answered · {failed} not; read in {} box(es), {} row(s) · {} refused · {} expired",
        tally.fetched, tally.rows_written, tally.failed, tally.expired
    );
    pool.close().await;
    Ok(())
}

/// `backend watch-fetch-queue`: the drain (`backend::fetch_drain`) as a process
/// beside the serving pod.
///
/// ⚠ No `migrate()` here: `backend serve` migrates, starting in the same pod at
/// the same moment.
pub(crate) async fn watch_fetch_queue(interval_s: u64, no_overpass: bool) -> Result<()> {
    init_tracing();
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    // Bounded, as the server's is: a hung mirror must not tie the drain up.
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_millis(
            backend::overpass::MIRROR_TIMEOUT_MS,
        ))
        .build()
        .context("building the HTTP client")?;
    let out = backend::fetch_drain::watch(
        &pool,
        &client,
        std::time::Duration::from_secs(interval_s),
        !no_overpass,
    )
    .await;
    pool.close().await;
    out
}

/// The queue, by kind, as every by-hand drain prints it first.
async fn print_queue_census(pool: &sqlx::MySqlPool) -> Result<()> {
    for c in backend::fetch_queue::census(pool).await? {
        println!(
            "queue {:<20} {:>6} due · {} resting after a failure · {} retired",
            c.kind, c.due, c.resting, c.retired
        );
    }
    Ok(())
}

/// The coordinates of a `POINT(…)` or `LINESTRING(…)`, in order.
fn wkt_coords(wkt: &str) -> Vec<(f64, f64)> {
    let inner = wkt
        .split_once('(')
        .and_then(|(_, r)| r.rsplit_once(')'))
        .map_or("", |(i, _)| i);
    inner
        .split(',')
        .filter_map(|p| {
            let mut it = p.split_whitespace().map(str::parse::<f64>);
            match (it.next(), it.next()) {
                (Some(Ok(a)), Some(Ok(b))) => Some((a, b)),
                _ => None,
            }
        })
        .collect()
}

/// `backend extract-check`: answer stored mirror boxes from an extract
/// (`backend::osm_extract`) and compare each feature with the row Overpass gave
/// for it. Reads only.
pub(crate) async fn extract_check(
    pbf: &str,
    bucket: &str,
    within: &str,
    since: &str,
    limit: i64,
) -> Result<()> {
    use sqlx::Row;
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    let w: Vec<f64> = within
        .split(',')
        .map(|x| x.trim().parse::<f64>())
        .collect::<Result<_, _>>()
        .context("--within is four numbers")?;
    anyhow::ensure!(w.len() == 4, "--within is min_lat,min_lon,max_lat,max_lon");
    let rows = sqlx::query(
        "SELECT CAST(min_lat AS DOUBLE) a, CAST(max_lat AS DOUBLE) b, \
                CAST(min_lon AS DOUBLE) c, CAST(max_lon AS DOUBLE) d, \
                CAST(UNIX_TIMESTAMP(fetched_at) AS SIGNED) f, \
                DATE_FORMAT(fetched_at, '%m-%d %H:%i') day \
         FROM osm_coverage WHERE feature_type = ? AND fetched_at >= ? \
           AND min_lat >= ? AND min_lon >= ? AND max_lat <= ? AND max_lon <= ? \
         ORDER BY fetched_at DESC LIMIT ?",
    )
    .bind(bucket)
    .bind(since)
    .bind(w[0])
    .bind(w[1])
    .bind(w[2])
    .bind(w[3])
    .bind(limit)
    .fetch_all(&pool)
    .await
    .context("reading coverage boxes")?;
    let boxes: Vec<backend::osm_extract::BoxQuestion> = rows
        .iter()
        .map(|r| {
            Ok(backend::osm_extract::BoxQuestion {
                bucket: bucket.to_string(),
                bbox: backend::osm_mirror::Bbox {
                    min_lat: r.try_get("a")?,
                    max_lat: r.try_get("b")?,
                    min_lon: r.try_get("c")?,
                    max_lon: r.try_get("d")?,
                },
            })
        })
        .collect::<Result<_>>()?;
    println!("{} {bucket} box(es) fetched since {since}", boxes.len());
    let venue_tags = backend::lean::venue_tags()?;
    let t0 = std::time::Instant::now();
    let answers =
        backend::osm_extract::answer(std::path::Path::new(pbf), &boxes, &[], &venue_tags)?;
    println!(
        "answered in {:.1} s; {} way(s) incomplete",
        t0.elapsed().as_secs_f64(),
        answers.incomplete_ways
    );

    // Every feature once, then the stored rows in batches: one query a row over
    // the tunnel was minutes a box.
    let mut seen: std::collections::HashSet<(String, i64)> = std::collections::HashSet::new();
    let mut feats: Vec<backend::osm_mirror::Feature> = Vec::new();
    for els in &answers.boxes {
        for el in els.iter().map(|i| &answers.elements[*i as usize]) {
            if let Some(f) = backend::osm_mirror::parse_element(el, &venue_tags)
                && seen.insert((f.osm_type.clone(), f.osm_id.0))
            {
                feats.push(f);
            }
        }
    }
    type Stored = (String, Option<String>, Option<String>, String, String);
    type StoredRow = (
        String,
        backend::osm_mirror::OsmId,
        String,
        Option<String>,
        Option<String>,
        String,
        String,
    );
    let mut stored: std::collections::HashMap<(String, i64), Stored> =
        std::collections::HashMap::new();
    for point in [true, false] {
        let ids: Vec<&backend::osm_mirror::Feature> =
            feats.iter().filter(|f| f.is_point() == point).collect();
        for chunk in ids.chunks(500) {
            // Each table's statement written out, for `DL-SQLX-SCHEMA-TRUTH`.
            let mut qb = sqlx::QueryBuilder::<sqlx::MySql>::new(if point {
                "SELECT osm_type, osm_id, feature_type, subtype, name, \
                 CAST(tags_json AS CHAR) t, ST_AsText(geom) g FROM osm_points \
                 WHERE (osm_type, osm_id) IN ("
            } else {
                "SELECT osm_type, osm_id, feature_type, subtype, name, \
                 CAST(tags_json AS CHAR) t, ST_AsText(geom) g FROM osm_lines \
                 WHERE (osm_type, osm_id) IN ("
            });
            let mut sep = qb.separated(", ");
            for f in chunk {
                sep.push("(")
                    .push_bind_unseparated(f.osm_type.clone())
                    .push_unseparated(", ")
                    .push_bind_unseparated(f.osm_id)
                    .push_unseparated(")");
            }
            qb.push(")");
            let rows: Vec<StoredRow> = qb.build_query_as().fetch_all(&pool).await?;
            for (ty, id, ft, sub, name, t, g) in rows {
                stored.insert((ty, id.0), (ft, sub, name, t, g));
            }
        }
    }
    // Per box: a feature that differs from its row, or has none, was either
    // edited after the box was fetched, or should have come with that fetch.
    let mut fields: std::collections::BTreeMap<&str, usize> = std::collections::BTreeMap::new();
    let mut shown = 0;
    let mut cmp: std::collections::HashMap<(String, i64), Option<Vec<&'static str>>> =
        std::collections::HashMap::new();
    for f in &feats {
        let Some((ft, sub, name, t, g)) = stored.get(&(f.osm_type.clone(), f.osm_id.0)) else {
            cmp.insert((f.osm_type.clone(), f.osm_id.0), None);
            continue;
        };
        let mut bad: Vec<&'static str> = Vec::new();
        if *ft != f.feature_type {
            bad.push("feature_type");
        }
        if *sub != f.subtype {
            bad.push("subtype");
        }
        if *name != f.name {
            bad.push("name");
        }
        let theirs: serde_json::Map<String, serde_json::Value> = serde_json::from_str(t)
            .with_context(|| format!("stored tags of {} {}", f.osm_type, f.osm_id))?;
        let mine: serde_json::Map<String, serde_json::Value> =
            serde_json::from_str(&f.tags_json)
                .with_context(|| format!("extract tags of {} {}", f.osm_type, f.osm_id))?;
        if theirs != mine {
            bad.push("tags");
        }
        let a = wkt_coords(g);
        let b = wkt_coords(&f.geom_wkt);
        let geom_same = a.len() == b.len()
            && a.iter()
                .zip(&b)
                .all(|(p, q)| (p.0 - q.0).abs() < 1e-9 && (p.1 - q.1).abs() < 1e-9);
        if !geom_same {
            bad.push("geometry");
        }
        for x in &bad {
            *fields.entry(x).or_default() += 1;
        }
        if !bad.is_empty() && shown < 5 {
            shown += 1;
            println!(
                "  differs: {} {} in {}",
                f.osm_type,
                f.osm_id,
                bad.join(", ")
            );
        }
        cmp.insert((f.osm_type.clone(), f.osm_id.0), Some(bad));
    }
    println!("{} feature(s) across the boxes", feats.len());
    for (k, n) in &fields {
        println!("  {k}: {n}");
    }
    println!(
        "box fetched   features  same  edited-since(differ/absent)  older-than-fetch(differ/absent)"
    );
    for (i, (r, els)) in rows.iter().zip(&answers.boxes).enumerate() {
        let fetched_ms = r.try_get::<i64, _>("f")? * 1000;
        let day: String = r.try_get("day")?;
        let (mut n, mut same, mut sd, mut sa, mut od, mut oa) = (0, 0, 0, 0, 0, 0);
        for el in els.iter().map(|i| &answers.elements[*i as usize]) {
            let Some(f) = backend::osm_mirror::parse_element(el, &venue_tags) else {
                continue;
            };
            n += 1;
            let kind: &'static str = if f.is_point() { "node" } else { "way" };
            let since = answers
                .edited_ms
                .get(&(kind, f.osm_id))
                .is_none_or(|t| *t >= fetched_ms);
            match cmp.get(&(f.osm_type.clone(), f.osm_id.0)) {
                Some(Some(bad)) if bad.is_empty() => same += 1,
                Some(Some(_)) if since => sd += 1,
                Some(Some(_)) => od += 1,
                _ if since => sa += 1,
                _ => oa += 1,
            }
        }
        println!("{i:>3} {day}  {n:>8} {same:>5}  {sd:>6} / {sa:<6}               {od:>6} / {oa}");
    }
    pool.close().await;
    Ok(())
}

/// `backend extract-osm`: the map queue answered from Geofabrik extracts
/// (`backend::extract_drain`). The home region, whose expired boxes are
/// refreshed, is the mirror plan's.
pub(crate) async fn extract_osm(dir: &str, dry_run: bool) -> Result<()> {
    init_tracing();
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    if !dry_run {
        backend::schema::migrate(&pool).await?;
    }
    let home = mirror_plan(&pool)
        .await?
        .map(|p| backend::osm_mirror::Bbox {
            min_lat: p.bbox.min_lat,
            max_lat: p.bbox.max_lat,
            min_lon: p.bbox.min_lon,
            max_lon: p.bbox.max_lon,
        });
    let client = backend::http::client()?;
    let venue_tags = backend::lean::venue_tags()?;
    let r = backend::extract_drain::run(
        &pool,
        &client,
        std::path::Path::new(dir),
        &venue_tags,
        home.as_ref(),
        dry_run,
    )
    .await?;
    let got: u64 = r.downloads.iter().map(|(_, b)| b).sum();
    println!(
        "{}answered {} box(es) for {} key(s), {} tile(s), {} row(s) · {} key(s) already covered · \
         {} refresh(es) outside home left · {} unheld · {} incomplete way(s) · downloaded {} \
         file(s), {} MB",
        if dry_run { "DRY RUN: " } else { "" },
        r.boxes,
        r.keys_answered,
        r.tiles,
        r.rows,
        r.covered,
        r.refreshes_left,
        r.unheld,
        r.incomplete_ways,
        r.downloads.len(),
        got / 1_000_000
    );
    for (id, b) in &r.downloads {
        println!("  downloaded {id}: {} MB", b / 1_000_000);
    }
    if !r.would_download.is_empty() {
        println!("  would download: {}", r.would_download.join(", "));
    }
    pool.close().await;
    Ok(())
}
