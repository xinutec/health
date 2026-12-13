//! The map queue answered from Geofabrik extracts, Overpass's replacement
//! (`backend extract-osm`, run by a CronJob).
//!
//! A run reads the waiting map questions and route tiles, sizes each box as the
//! drain did ([`crate::osm_mirror::half_width_for`], and a key an earlier box
//! covers rides on it), finds the regions that hold each box whole
//! ([`crate::osm_regions::cover`]), and reads each region's file once
//! ([`crate::osm_extract::answer`]) for every box in it. A region's file is
//! downloaded only when a question needs it and kept [`FILE_DAYS`] days, so a
//! region is fetched at most once a week.
//!
//! What it leaves: a refresh of an expired box outside the home region (an old
//! trip's map stands as stored rather than costing a country's download), and a
//! box no set of regions holds whole (it rests as a failure would).

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result};
use serde_json::Value;
use sqlx::MySqlPool;

use crate::osm_extract::{self, BoxQuestion, TileQuestion};
use crate::osm_mirror::{self, Bbox};
use crate::osm_regions::{self, Region};
use crate::{fetch_queue, lean, route_mirror};

/// How long a downloaded file answers before a question that needs it fetches
/// it again: Geofabrik rebuilds daily, and a week is the freshness the mirror
/// has always kept ([`crate::osm_mirror`] boxes expire after weeks).
pub const FILE_DAYS: u64 = 7;

/// Keys read per kind in one run: every waiting key of London's backlog.
pub const KEYS_PER_KIND: i64 = 100_000;

/// What one run did.
#[derive(Debug, Default)]
pub struct Run {
    /// Keys an existing box already answers, cleared.
    pub covered: u64,
    /// Boxes answered from the files, and the keys they cleared.
    pub boxes: u64,
    pub keys_answered: u64,
    pub tiles: u64,
    pub rows: u64,
    /// Refreshes outside the home region, left as they are.
    pub refreshes_left: u64,
    /// Boxes and tiles no set of regions holds whole.
    pub unheld: u64,
    /// `(region, bytes)` downloaded this run.
    pub downloads: Vec<(String, u64)>,
    /// A dry run's regions that would have been downloaded, and were not read.
    pub would_download: Vec<String>,
    /// Selected ways the file held only in part, dropped.
    pub incomplete_ways: u64,
}

/// A planned box: its bucket, its box, and the keys it answers.
struct Planned {
    kind: String,
    bucket: String,
    bbox: Bbox,
    keys: Vec<String>,
}

fn is_fresh(path: &Path) -> bool {
    file_age(path).is_some_and(|a| a < Duration::from_secs(FILE_DAYS * 86_400))
}

fn file_age(path: &Path) -> Option<Duration> {
    let m = std::fs::metadata(path).ok()?.modified().ok()?;
    SystemTime::now().duration_since(m).ok()
}

/// The file at `url`, at `path`, downloaded again when older than
/// [`FILE_DAYS`]. Returns the bytes downloaded (0 when the kept file served).
async fn fresh_file(client: &reqwest::Client, url: &str, path: &Path) -> Result<u64> {
    if is_fresh(path) {
        return Ok(0);
    }
    use tokio::io::AsyncWriteExt;
    let part = path.with_extension("part");
    let mut res = client
        .get(url)
        .header("User-Agent", crate::overpass::USER_AGENT)
        .send()
        .await
        .with_context(|| format!("downloading {url}"))?
        .error_for_status()
        .with_context(|| format!("downloading {url}"))?;
    let mut f = tokio::fs::File::create(&part)
        .await
        .with_context(|| format!("creating {}", part.display()))?;
    let mut bytes = 0u64;
    while let Some(chunk) = res
        .chunk()
        .await
        .with_context(|| format!("reading {url}"))?
    {
        bytes += chunk.len() as u64;
        f.write_all(&chunk).await?;
    }
    f.flush().await?;
    drop(f);
    tokio::fs::rename(&part, path)
        .await
        .with_context(|| format!("keeping {}", path.display()))?;
    Ok(bytes)
}

/// Remove the files in `dir` older than [`FILE_DAYS`]: nothing asked for them
/// this week.
fn sweep(dir: &Path) -> Result<()> {
    for e in std::fs::read_dir(dir).with_context(|| format!("listing {}", dir.display()))? {
        let p = e?.path();
        if p.extension().is_some_and(|x| x == "pbf" || x == "part")
            && file_age(&p).is_some_and(|a| a >= Duration::from_secs(FILE_DAYS * 86_400))
        {
            std::fs::remove_file(&p).with_context(|| format!("removing {}", p.display()))?;
        }
    }
    Ok(())
}

/// Merge tile bodies read from several files: each element once.
fn merge_bodies(bodies: &[String]) -> Result<String> {
    let mut seen: BTreeSet<(String, i64)> = BTreeSet::new();
    let mut rels: Vec<Value> = Vec::new();
    let mut nodes: Vec<Value> = Vec::new();
    for b in bodies {
        for e in crate::overpass::elements(b)? {
            let ty = e
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let id = e.get("id").and_then(Value::as_i64).unwrap_or(0);
            if seen.insert((ty.clone(), id)) {
                if ty == "relation" {
                    rels.push(e);
                } else {
                    nodes.push(e);
                }
            }
        }
    }
    let id = |e: &Value| e.get("id").and_then(Value::as_i64).unwrap_or(0);
    rels.sort_by_key(id);
    nodes.sort_by_key(id);
    rels.extend(nodes);
    Ok(serde_json::json!({ "version": 0.6, "elements": rels }).to_string())
}

/// Answer the waiting map questions from the extracts in `dir`. `home` is the
/// region whose expired boxes are refreshed. `dry_run` writes nothing and
/// downloads nothing: it reads the files already kept, and names the rest.
pub async fn run(
    pool: &MySqlPool,
    client: &reqwest::Client,
    dir: &Path,
    venue_tags: &[(String, Vec<String>)],
    home: Option<&Bbox>,
    dry_run: bool,
) -> Result<Run> {
    let mut out = Run::default();
    std::fs::create_dir_all(dir).with_context(|| format!("creating {}", dir.display()))?;
    let vocab = osm_mirror::venue_vocab(venue_tags);
    let now_ms = chrono::Utc::now().timestamp_millis();
    let in_home = |lat: f64, lon: f64| {
        home.is_some_and(|h| {
            lat >= h.min_lat && lat <= h.max_lat && lon >= h.min_lon && lon <= h.max_lon
        })
    };

    // The boxes, sized and merged as the drain would have asked them.
    let mut planned: Vec<Planned> = Vec::new();
    let mut tiles: Vec<(String, String, TileQuestion)> = Vec::new();
    for c in fetch_queue::census(pool).await? {
        if c.due == 0 {
            continue;
        }
        if let Some(mode) = route_mirror::mode_of(&c.kind) {
            for p in fetch_queue::due(pool, &c.kind, KEYS_PER_KIND).await? {
                match route_mirror::parse_queue_key(&p.key) {
                    Some(tile) => tiles.push((
                        c.kind.clone(),
                        p.key,
                        TileQuestion {
                            mode: mode.to_string(),
                            tile,
                        },
                    )),
                    None if !dry_run => {
                        fetch_queue::Attempt::resumed(pool, &c.kind, &p.key)
                            .retire("unparseable tile key")
                            .await?;
                    }
                    None => {}
                }
            }
            continue;
        }
        let Some(bucket) = osm_mirror::bucket_of(&c.kind).map(str::to_string) else {
            continue;
        };
        let bucket_vocab = osm_mirror::vocab_for(&bucket, &vocab);
        let mut boxes = osm_mirror::coverage_rows(pool, &bucket, bucket_vocab).await?;
        let stored = boxes.len();
        let first = planned.len();
        for p in fetch_queue::due(pool, &c.kind, KEYS_PER_KIND).await? {
            let Some((lat, lon, radius_m)) = osm_mirror::parse_queue_key(&p.key) else {
                if !dry_run {
                    fetch_queue::Attempt::resumed(pool, &c.kind, &p.key)
                        .retire("unparseable key")
                        .await?;
                }
                continue;
            };
            if p.refresh && !in_home(lat, lon) {
                out.refreshes_left += 1;
                continue;
            }
            // Covered by a stored box: cleared. By one planned here: it rides
            // on that box. Only a box holding the disc's centre can hold the
            // disc, so only those go to the coverage rule.
            let holds = |b: &lean::CoverageRow| {
                lat >= b.min_lat && lat <= b.max_lat && lon >= b.min_lon && lon <= b.max_lon
            };
            let near_stored: Vec<lean::CoverageRow> = boxes[..stored]
                .iter()
                .filter(|b| holds(b))
                .cloned()
                .collect();
            if !near_stored.is_empty()
                && lean::osm_covered(lat, lon, radius_m, &near_stored, now_ms, false)?
            {
                if !dry_run {
                    fetch_queue::Attempt::resumed(pool, &c.kind, &p.key)
                        .done()
                        .await?;
                }
                out.covered += 1;
                continue;
            }
            let mut rides = None;
            for j in stored..boxes.len() {
                if holds(&boxes[j])
                    && lean::osm_covered(lat, lon, radius_m, &boxes[j..=j], now_ms, false)?
                {
                    rides = Some(j);
                    break;
                }
            }
            if let Some(j) = rides {
                planned[first + (j - stored)].keys.push(p.key);
                continue;
            }
            let half_width_m = match osm_mirror::half_width_for(&bucket, radius_m) {
                Ok(w) => w,
                Err(e) => {
                    if !dry_run {
                        fetch_queue::Attempt::resumed(pool, &c.kind, &p.key)
                            .retire(&e.to_string())
                            .await?;
                    }
                    continue;
                }
            };
            let bbox = osm_mirror::fetch_bbox_around(lat, lon, half_width_m);
            boxes.push(lean::CoverageRow {
                min_lat: bbox.min_lat,
                max_lat: bbox.max_lat,
                min_lon: bbox.min_lon,
                max_lon: bbox.max_lon,
                fetched_at: Some(now_ms),
            });
            planned.push(Planned {
                kind: c.kind.clone(),
                bucket: bucket.clone(),
                bbox,
                keys: vec![p.key],
            });
        }
    }
    if planned.is_empty() && tiles.is_empty() {
        sweep(dir)?;
        return Ok(out);
    }

    // The regions holding each box and tile whole.
    let index_path = dir.join("index-v1.json");
    if !(dry_run && index_path.exists()) {
        fresh_file(client, osm_regions::INDEX_URL, &index_path).await?;
    }
    let regions: Vec<Region> = osm_regions::parse_index(
        &std::fs::read_to_string(&index_path).context("reading the Geofabrik index")?,
    )?;
    let tile_bbox = |t: &TileQuestion| Bbox {
        min_lat: t.tile.min_lat,
        max_lat: t.tile.max_lat,
        min_lon: t.tile.min_lon,
        max_lon: t.tile.max_lon,
    };
    let box_regions: Vec<Option<Vec<usize>>> = planned
        .iter()
        .map(|p| osm_regions::cover(&regions, &p.bbox))
        .collect();
    let tile_regions: Vec<Option<Vec<usize>>> = tiles
        .iter()
        .map(|(_, _, t)| osm_regions::cover(&regions, &tile_bbox(t)))
        .collect();
    let mut by_region: BTreeMap<usize, (Vec<usize>, Vec<usize>)> = BTreeMap::new();
    for (i, rs) in box_regions.iter().enumerate() {
        for r in rs.iter().flatten() {
            by_region.entry(*r).or_default().0.push(i);
        }
    }
    for (i, rs) in tile_regions.iter().enumerate() {
        for r in rs.iter().flatten() {
            by_region.entry(*r).or_default().1.push(i);
        }
    }

    // Each region's file once, for every box and tile in it.
    let mut features: HashMap<(String, i64), osm_mirror::Feature> = HashMap::new();
    let mut read: BTreeSet<usize> = BTreeSet::new();
    let mut tile_bodies: Vec<Vec<String>> = vec![Vec::new(); tiles.len()];
    for (r, (bix, tix)) in &by_region {
        let region = &regions[*r];
        let path: PathBuf = dir.join(format!("{}.osm.pbf", region.id));
        if dry_run && !is_fresh(&path) {
            out.would_download.push(format!(
                "{} ({} box(es), {} tile(s))",
                region.id,
                bix.len(),
                tix.len()
            ));
            continue;
        }
        let got = fresh_file(client, &region.pbf_url, &path).await?;
        if got > 0 {
            out.downloads.push((region.id.clone(), got));
        }
        let qs: Vec<BoxQuestion> = bix
            .iter()
            .map(|i| BoxQuestion {
                bucket: planned[*i].bucket.clone(),
                bbox: planned[*i].bbox,
            })
            .collect();
        let ts: Vec<TileQuestion> = tix.iter().map(|i| tiles[*i].2.clone()).collect();
        let path2 = path.clone();
        let venue = venue_tags.to_vec();
        let a = tokio::task::spawn_blocking(move || osm_extract::answer(&path2, &qs, &ts, &venue))
            .await
            .context("the extract reader panicked")??;
        read.insert(*r);
        out.incomplete_ways += a.incomplete_ways;
        for ix in &a.boxes {
            for e in ix.iter().map(|i| &a.elements[*i as usize]) {
                if let Some(f) = osm_mirror::parse_element(e, venue_tags) {
                    features
                        .entry((f.osm_type.clone(), f.osm_id.0))
                        .or_insert(f);
                }
            }
        }
        for (k, body) in tix.iter().zip(a.tiles) {
            tile_bodies[*k].push(body);
        }
        tracing::info!(
            "extract {}: {} box(es), {} tile(s){}",
            region.id,
            bix.len(),
            tix.len(),
            if got > 0 {
                format!(", downloaded {got} bytes")
            } else {
                String::new()
            }
        );
    }

    // The rows, then each box's coverage: a coverage row promises the rows.
    if !dry_run {
        let all: Vec<osm_mirror::Feature> = features.into_values().collect();
        out.rows = osm_mirror::upsert_features(pool, &all).await?;
    }
    for (p, rs) in planned.iter().zip(&box_regions) {
        if rs.is_none() {
            out.unheld += 1;
            if !dry_run {
                for k in &p.keys {
                    let a = fetch_queue::claim(pool, &p.kind, k).await?;
                    a.failed("no Geofabrik region holds this box whole").await?;
                }
            }
            continue;
        }
        if rs.iter().flatten().any(|r| !read.contains(r)) {
            continue;
        }
        out.boxes += 1;
        out.keys_answered += p.keys.len() as u64;
        if !dry_run {
            osm_mirror::record_coverage(
                pool,
                &p.bucket,
                &p.bbox,
                osm_mirror::vocab_for(&p.bucket, &vocab),
            )
            .await?;
            for k in &p.keys {
                fetch_queue::Attempt::resumed(pool, &p.kind, k)
                    .done()
                    .await?;
            }
        }
    }
    for (((kind, key, t), rs), bodies) in tiles.iter().zip(&tile_regions).zip(&tile_bodies) {
        if rs.is_none() {
            out.unheld += 1;
            if !dry_run {
                let a = fetch_queue::claim(pool, kind, key).await?;
                a.failed("no Geofabrik region holds this tile whole")
                    .await?;
            }
            continue;
        }
        if rs.iter().flatten().any(|r| !read.contains(r)) {
            continue;
        }
        let routes = lean::extract_routes(&t.mode, &merge_bodies(bodies)?)?;
        out.tiles += 1;
        if !dry_run {
            out.rows += route_mirror::merge_tile(pool, &t.mode, &t.tile, &routes).await?;
            fetch_queue::Attempt::resumed(pool, kind, key)
                .done()
                .await?;
        }
    }
    sweep(dir)?;
    Ok(out)
}
