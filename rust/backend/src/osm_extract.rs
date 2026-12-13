//! The map mirror answered from a Geofabrik extract (`.osm.pbf`) instead of
//! Overpass, whose public servers banned us and whose policy is past our volume.
//!
//! One read of a region's file answers every waiting box and route tile in it,
//! as Overpass would have: a box gets each element its bucket's filters
//! ([`crate::osm_mirror::tag_filters`]) select inside it (`out tags geom`: a
//! node inside the box, a way with a vertex inside or a segment crossing it,
//! with its whole geometry); a route tile gets its route relations (one with a
//! member node inside or a member way crossing it) and their member nodes
//! (`out body; node(r); out body;`).
//!
//! Four passes over the file, so memory follows the questions rather than the
//! region: the route relations, the nodes near a question (their coordinates,
//! and the tagged ones a question selects), the ways, then the far vertices of
//! the selected ways. ⚠ A way is tested on the vertices within one grid cell
//! ([`CELL_DEG`]) of a question: a way crossing a box with no vertex that near
//! it (a straight segment of several kilometres right across) is missed.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;

use anyhow::{Context, Result};
use osmpbf::{Element as Pbf, ElementReader, RelMemberType};
use serde_json::{Map, Value, json};

use crate::lean::MirrorTile;
use crate::osm_mirror::{Bbox, Element, LatLon, OsmId, TagFilter};

/// The grid the questions are indexed on, degrees: a node is read when its cell
/// or a neighbouring one holds a question.
pub const CELL_DEG: f64 = 0.05;

/// The route values each mode's relations carry, as
/// `Verified.Geo.OsmBusRoutes` / `OsmRailStops` query them.
pub fn route_values(mode: &str) -> Option<&'static [&'static str]> {
    match mode {
        "bus" => Some(&["bus"]),
        "rail" => Some(&["subway", "train", "light_rail", "tram"]),
        _ => None,
    }
}

/// One box to answer: its bucket's filters over it.
#[derive(Debug, Clone)]
pub struct BoxQuestion {
    pub bucket: String,
    pub bbox: Bbox,
}

/// One route tile to answer.
#[derive(Debug, Clone)]
pub struct TileQuestion {
    pub mode: String,
    pub tile: MirrorTile,
}

/// What the file answers, in the questions' order.
#[derive(Debug, Default)]
pub struct Answers {
    /// Every element a box selected, each once.
    pub elements: Vec<Element>,
    /// Each box's elements, as indexes into `elements`, in the order `out tags
    /// geom` gives them (nodes, then ways, each by id).
    pub boxes: Vec<Vec<u32>>,
    /// Each tile's Overpass-shaped body.
    pub tiles: Vec<String>,
    /// Selected ways with a vertex the file does not hold, dropped.
    pub incomplete_ways: u64,
    /// When each answered element was last edited (Unix ms), by `(type, id)`,
    /// where the file says.
    pub edited_ms: HashMap<(&'static str, OsmId), i64>,
}

/// A coordinate in the file's own unit, 1e-7 degrees.
type Fixed = (i32, i32);

fn deg(fixed: i32) -> f64 {
    // Both exact in f64, so the quotient is the nearest double to the decimal
    // Overpass prints: the value its answer parsed to.
    f64::from(fixed) / 1e7
}

fn cell_of(lat: f64, lon: f64) -> (i32, i32) {
    (
        (lat / CELL_DEG).floor() as i32,
        (lon / CELL_DEG).floor() as i32,
    )
}

fn inside(b: &Bbox, lat: f64, lon: f64) -> bool {
    lat >= b.min_lat && lat <= b.max_lat && lon >= b.min_lon && lon <= b.max_lon
}

/// Does the segment `p`–`q` touch the box? Either end inside, or it crosses an
/// edge.
fn segment_touches(b: &Bbox, p: (f64, f64), q: (f64, f64)) -> bool {
    if inside(b, p.0, p.1) || inside(b, q.0, q.1) {
        return true;
    }
    // Liang–Barsky clipping on (lat, lon).
    let (dx, dy) = (q.0 - p.0, q.1 - p.1);
    let mut t0 = 0.0_f64;
    let mut t1 = 1.0_f64;
    for (pk, qk) in [
        (-dx, p.0 - b.min_lat),
        (dx, b.max_lat - p.0),
        (-dy, p.1 - b.min_lon),
        (dy, b.max_lon - p.1),
    ] {
        if pk == 0.0 {
            if qk < 0.0 {
                return false;
            }
        } else {
            let r = qk / pk;
            if pk < 0.0 {
                t0 = t0.max(r);
            } else {
                t1 = t1.min(r);
            }
            if t0 > t1 {
                return false;
            }
        }
    }
    true
}

/// Does a way with these vertices (`None` where unread) touch the box?
fn way_touches(b: &Bbox, pts: &[Option<(f64, f64)>]) -> bool {
    if pts.iter().flatten().any(|&(la, lo)| inside(b, la, lo)) {
        return true;
    }
    pts.windows(2).any(|w| match (w[0], w[1]) {
        (Some(p), Some(q)) => segment_touches(b, p, q),
        _ => false,
    })
}

/// The cells a box covers, grown by `grow` cells on each side.
fn cells_of(b: &Bbox, grow: i32) -> impl Iterator<Item = (i32, i32)> {
    let (la0, lo0) = cell_of(b.min_lat, b.min_lon);
    let (la1, lo1) = cell_of(b.max_lat, b.max_lon);
    (la0 - grow..=la1 + grow).flat_map(move |la| (lo0 - grow..=lo1 + grow).map(move |lo| (la, lo)))
}

/// Tags sorted by key, as Overpass writes them.
fn sorted_tags<'a>(tags: impl Iterator<Item = (&'a str, &'a str)>) -> Map<String, Value> {
    let sorted: BTreeMap<&str, &str> = tags.collect();
    sorted
        .into_iter()
        .map(|(k, v)| (k.to_string(), Value::String(v.to_string())))
        .collect()
}

/// A route relation, as `out body` writes it.
struct Route {
    id: OsmId,
    modes: Vec<usize>,
    members: Vec<(RelMemberType, OsmId, String)>,
    tags: Map<String, Value>,
}

/// A node a route names, as `out body` writes it.
struct RouteNode {
    at: Fixed,
    tags: Map<String, Value>,
}

/// A selected way, its geometry filled in by the last pass.
struct Way {
    tags: Map<String, Value>,
    refs: Vec<OsmId>,
}

/// Answer `boxes` and `tiles` from the extract at `path`.
pub fn answer(
    path: &Path,
    boxes: &[BoxQuestion],
    tiles: &[TileQuestion],
    venue_tags: &[(String, Vec<String>)],
) -> Result<Answers> {
    // The filters, by bucket, and the boxes, by cell.
    let mut buckets: Vec<String> = boxes.iter().map(|q| q.bucket.clone()).collect();
    buckets.sort();
    buckets.dedup();
    let filters: Vec<Vec<TagFilter>> = buckets
        .iter()
        .map(|b| {
            crate::osm_mirror::tag_filters(b, venue_tags)
                .with_context(|| format!("no filters for bucket {b}"))
        })
        .collect::<Result<_>>()?;
    let bucket_of: Vec<usize> = boxes
        .iter()
        .map(|q| buckets.binary_search(&q.bucket).unwrap_or(0))
        .collect();
    let mut box_cells: HashMap<(i32, i32), Vec<usize>> = HashMap::new();
    let mut near: HashSet<(i32, i32)> = HashSet::new();
    for (i, q) in boxes.iter().enumerate() {
        for c in cells_of(&q.bbox, 0) {
            box_cells.entry(c).or_default().push(i);
        }
        near.extend(cells_of(&q.bbox, 1));
    }
    let tile_boxes: Vec<Bbox> = tiles
        .iter()
        .map(|t| Bbox {
            min_lat: t.tile.min_lat,
            max_lat: t.tile.max_lat,
            min_lon: t.tile.min_lon,
            max_lon: t.tile.max_lon,
        })
        .collect();
    for b in &tile_boxes {
        near.extend(cells_of(b, 1));
    }
    let mut modes: Vec<String> = tiles.iter().map(|t| t.mode.clone()).collect();
    modes.sort();
    modes.dedup();
    let mode_values: Vec<&[&str]> = modes
        .iter()
        .map(|m| route_values(m).with_context(|| format!("no route mirror for mode {m:?}")))
        .collect::<Result<_>>()?;

    // Pass 1: the route relations of the modes asked for.
    let mut routes: Vec<Route> = Vec::new();
    if !tiles.is_empty() {
        ElementReader::from_path(path)
            .with_context(|| format!("opening {}", path.display()))?
            .for_each(|el| {
                let Pbf::Relation(r) = el else { return };
                let Some(route) = r.tags().find(|(k, _)| *k == "route").map(|(_, v)| v) else {
                    return;
                };
                let hit: Vec<usize> = mode_values
                    .iter()
                    .enumerate()
                    .filter(|(_, vs)| vs.contains(&route))
                    .map(|(i, _)| i)
                    .collect();
                if hit.is_empty() {
                    return;
                }
                routes.push(Route {
                    id: OsmId(r.id()),
                    modes: hit,
                    members: r
                        .members()
                        .map(|m| {
                            let role = m.role().unwrap_or("").to_string();
                            (m.member_type, OsmId(m.member_id), role)
                        })
                        .collect(),
                    tags: sorted_tags(r.tags()),
                });
            })
            .context("reading the route relations")?;
    }
    let route_node_ids: HashSet<OsmId> = routes
        .iter()
        .flat_map(|r| r.members.iter())
        .filter(|(t, _, _)| *t == RelMemberType::Node)
        .map(|(_, id, _)| *id)
        .collect();
    let route_way_ids: HashSet<OsmId> = routes
        .iter()
        .flat_map(|r| r.members.iter())
        .filter(|(t, _, _)| *t == RelMemberType::Way)
        .map(|(_, id, _)| *id)
        .collect();

    // Pass 2: the nodes near a question, the tagged ones a box selects, and
    // every node a route names.
    let mut coord_ids: Vec<OsmId> = Vec::new();
    let mut coords: Vec<Fixed> = Vec::new();
    let mut elements: Vec<Element> = Vec::new();
    let mut picks: Vec<Vec<u32>> = vec![Vec::new(); boxes.len()];
    let mut route_nodes: HashMap<OsmId, RouteNode> = HashMap::new();
    let mut edited_ms: HashMap<(&'static str, OsmId), i64> = HashMap::new();
    let mut on_node = |id: OsmId,
                       la: i32,
                       lo: i32,
                       ts: Option<i64>,
                       tags: &mut dyn Iterator<Item = (&str, &str)>| {
        let (lat, lon) = (deg(la), deg(lo));
        let is_near = near.contains(&cell_of(lat, lon));
        let named_by_route = route_node_ids.contains(&id);
        if !is_near && !named_by_route {
            return;
        }
        if is_near {
            coord_ids.push(id);
            coords.push((la, lo));
        }
        let tag_list: Vec<(&str, &str)> = tags.collect();
        if named_by_route {
            route_nodes.insert(
                id,
                RouteNode {
                    at: (la, lo),
                    tags: sorted_tags(tag_list.iter().copied()),
                },
            );
        }
        if tag_list.is_empty() {
            return;
        }
        let tag = |k: &str| tag_list.iter().find(|(kk, _)| *kk == k).map(|(_, v)| *v);
        let Some(qs) = box_cells.get(&cell_of(lat, lon)) else {
            return;
        };
        let mut index: Option<u32> = None;
        for &q in qs {
            let fs = &filters[bucket_of[q]];
            if fs.iter().any(|f| f.matches("node", tag)) && inside(&boxes[q].bbox, lat, lon) {
                let i = *index.get_or_insert_with(|| {
                    if let Some(t) = ts {
                        edited_ms.insert(("node", id), t);
                    }
                    elements.push(Element {
                        kind: Some("node".into()),
                        id: Some(id),
                        lat: Some(lat),
                        lon: Some(lon),
                        tags: sorted_tags(tag_list.iter().copied()),
                        geometry: None,
                    });
                    (elements.len() - 1) as u32
                });
                picks[q].push(i);
            }
        }
    };
    ElementReader::from_path(path)?
        .for_each(|el| match el {
            Pbf::Node(n) => on_node(
                OsmId(n.id()),
                n.decimicro_lat(),
                n.decimicro_lon(),
                n.info().milli_timestamp(),
                &mut n.tags(),
            ),
            Pbf::DenseNode(n) => on_node(
                OsmId(n.id()),
                n.decimicro_lat(),
                n.decimicro_lon(),
                n.info().map(|i| i.milli_timestamp()),
                &mut n.tags(),
            ),
            _ => {}
        })
        .context("reading the nodes")?;
    // Geofabrik writes nodes in id order; sorted here if a file does not.
    if !coord_ids.windows(2).all(|w| w[0] < w[1]) {
        let mut both: Vec<(OsmId, Fixed)> = coord_ids.into_iter().zip(coords).collect();
        both.sort_unstable_by_key(|(id, _)| *id);
        (coord_ids, coords) = both.into_iter().unzip();
    }
    let coord = |id: OsmId, extra: &HashMap<OsmId, Fixed>| -> Option<Fixed> {
        coord_ids
            .binary_search(&id)
            .ok()
            .map(|i| coords[i])
            .or_else(|| extra.get(&id).copied())
    };
    let none: HashMap<OsmId, Fixed> = HashMap::new();

    // Pass 3: the ways a box selects, and the routes' member ways' vertices.
    let mut ways: Vec<Way> = Vec::new();
    let mut way_elements: Vec<u32> = Vec::new();
    let mut route_way_pts: HashMap<OsmId, Vec<Option<(f64, f64)>>> = HashMap::new();
    ElementReader::from_path(path)?
        .for_each(|el| {
            let Pbf::Way(w) = el else { return };
            let id = OsmId(w.id());
            let is_route_way = route_way_ids.contains(&id);
            let tag_list: Vec<(&str, &str)> = w.tags().collect();
            let tag = |k: &str| tag_list.iter().find(|(kk, _)| *kk == k).map(|(_, v)| *v);
            let wanted: Vec<usize> = filters
                .iter()
                .enumerate()
                .filter(|(_, fs)| fs.iter().any(|f| f.matches("way", tag)))
                .map(|(i, _)| i)
                .collect();
            if wanted.is_empty() && !is_route_way {
                return;
            }
            let refs: Vec<OsmId> = w.refs().map(OsmId).collect();
            let pts: Vec<Option<(f64, f64)>> = refs
                .iter()
                .map(|r| coord(*r, &none).map(|(la, lo)| (deg(la), deg(lo))))
                .collect();
            if is_route_way {
                route_way_pts.insert(id, pts.clone());
            }
            if wanted.is_empty() {
                return;
            }
            // The boxes the way's known vertices could reach.
            let known: Vec<(f64, f64)> = pts.iter().flatten().copied().collect();
            if known.is_empty() {
                return;
            }
            let span = Bbox {
                min_lat: known.iter().map(|p| p.0).fold(f64::INFINITY, f64::min),
                max_lat: known.iter().map(|p| p.0).fold(f64::NEG_INFINITY, f64::max),
                min_lon: known.iter().map(|p| p.1).fold(f64::INFINITY, f64::min),
                max_lon: known.iter().map(|p| p.1).fold(f64::NEG_INFINITY, f64::max),
            };
            let mut candidates: Vec<usize> = cells_of(&span, 0)
                .filter_map(|c| box_cells.get(&c))
                .flatten()
                .copied()
                .filter(|q| wanted.contains(&bucket_of[*q]))
                .collect();
            candidates.sort_unstable();
            candidates.dedup();
            let mut index: Option<u32> = None;
            for q in candidates {
                if way_touches(&boxes[q].bbox, &pts) {
                    let i = *index.get_or_insert_with(|| {
                        if let Some(t) = w.info().milli_timestamp() {
                            edited_ms.insert(("way", id), t);
                        }
                        ways.push(Way {
                            tags: sorted_tags(tag_list.iter().copied()),
                            refs: refs.clone(),
                        });
                        elements.push(Element {
                            kind: Some("way".into()),
                            id: Some(id),
                            lat: None,
                            lon: None,
                            tags: Map::new(),
                            geometry: None,
                        });
                        way_elements.push((elements.len() - 1) as u32);
                        (elements.len() - 1) as u32
                    });
                    picks[q].push(i);
                }
            }
        })
        .context("reading the ways")?;

    // Pass 4: the selected ways' vertices that lay outside the questions' cells.
    let missing: HashSet<OsmId> = ways
        .iter()
        .flat_map(|w| w.refs.iter())
        .filter(|r| coord(**r, &none).is_none())
        .copied()
        .collect();
    let mut extra: HashMap<OsmId, Fixed> = HashMap::new();
    if !missing.is_empty() {
        let mut on_far = |id: OsmId, la: i32, lo: i32| {
            if missing.contains(&id) {
                extra.insert(id, (la, lo));
            }
        };
        ElementReader::from_path(path)?
            .for_each(|el| match el {
                Pbf::Node(n) => on_far(OsmId(n.id()), n.decimicro_lat(), n.decimicro_lon()),
                Pbf::DenseNode(n) => on_far(OsmId(n.id()), n.decimicro_lat(), n.decimicro_lon()),
                _ => {}
            })
            .context("reading the selected ways' far vertices")?;
    }
    let mut incomplete_ways = 0u64;
    for (w, &e) in ways.into_iter().zip(&way_elements) {
        let geometry: Option<Vec<Option<LatLon>>> = w
            .refs
            .iter()
            .map(|r| {
                coord(*r, &extra).map(|(la, lo)| {
                    Some(LatLon {
                        lat: deg(la),
                        lon: deg(lo),
                    })
                })
            })
            .collect();
        if geometry.is_none() {
            incomplete_ways += 1;
        }
        let el = &mut elements[e as usize];
        el.tags = w.tags;
        el.geometry = geometry;
    }

    // Each box's elements: nodes, then ways, each by id, as Overpass sorts.
    let order = |e: &Element| (e.kind.as_deref() != Some("node"), e.id.map_or(0, |i| i.0));
    let box_answers: Vec<Vec<u32>> = picks
        .into_iter()
        .map(|mut ix| {
            ix.sort_unstable_by_key(|i| order(&elements[*i as usize]));
            ix.dedup();
            ix.retain(|i| {
                let e = &elements[*i as usize];
                e.kind.as_deref() == Some("node") || e.geometry.is_some()
            });
            ix
        })
        .collect();

    // Each tile's routes and their nodes.
    let tile_answers: Vec<String> = tiles
        .iter()
        .zip(&tile_boxes)
        .map(|(t, b)| {
            let m = modes.binary_search(&t.mode).unwrap_or(0);
            let mut rels: Vec<&Route> = routes
                .iter()
                .filter(|r| r.modes.contains(&m))
                .filter(|r| {
                    r.members.iter().any(|(ty, id, _)| match ty {
                        RelMemberType::Node => route_nodes
                            .get(id)
                            .is_some_and(|n| inside(b, deg(n.at.0), deg(n.at.1))),
                        RelMemberType::Way => {
                            route_way_pts.get(id).is_some_and(|pts| way_touches(b, pts))
                        }
                        RelMemberType::Relation => false,
                    })
                })
                .collect();
            rels.sort_unstable_by_key(|r| r.id);
            let mut node_ids: Vec<OsmId> = rels
                .iter()
                .flat_map(|r| r.members.iter())
                .filter(|(ty, _, _)| *ty == RelMemberType::Node)
                .map(|(_, id, _)| *id)
                .collect();
            node_ids.sort_unstable();
            node_ids.dedup();
            let mut out: Vec<Value> = rels.iter().map(|r| relation_json(r)).collect();
            out.extend(node_ids.iter().filter_map(|id| {
                route_nodes.get(id).map(|n| {
                    let mut o = json!({
                        "type": "node", "id": id, "lat": deg(n.at.0), "lon": deg(n.at.1),
                    });
                    if !n.tags.is_empty() {
                        o["tags"] = Value::Object(n.tags.clone());
                    }
                    o
                })
            }));
            json!({ "version": 0.6, "elements": out }).to_string()
        })
        .collect();

    Ok(Answers {
        elements,
        boxes: box_answers,
        tiles: tile_answers,
        incomplete_ways,
        edited_ms,
    })
}

fn relation_json(r: &Route) -> Value {
    let members: Vec<Value> = r
        .members
        .iter()
        .map(|(ty, id, role)| {
            let ty = match ty {
                RelMemberType::Node => "node",
                RelMemberType::Way => "way",
                RelMemberType::Relation => "relation",
            };
            json!({ "type": ty, "ref": id, "role": role })
        })
        .collect();
    let mut o = json!({ "type": "relation", "id": r.id, "members": members });
    if !r.tags.is_empty() {
        o["tags"] = Value::Object(r.tags.clone());
    }
    o
}
