//! Which Geofabrik extracts hold a box whole (`osm_extract` reads them).
//!
//! Geofabrik's index (`index-v1.json`) names each region, its `.osm.pbf` and the
//! polygon it was cut to. An extract holds every element inside its polygon, and
//! a way crossing it whole, so a box is answered completely by the files whose
//! polygons together contain it. A box no set of regions contains (one reaching
//! out to sea) is not answered: from a partial file it would be stored half
//! empty.
//!
//! Neighbouring regions' polygons do not quite meet: slivers a few metres wide
//! lie between them. A box is held when what the union leaves of it is only
//! such slivers ([`SLIVER_M`]); a gap wider than that (the Thames estuary,
//! between Essex and Kent, is kilometres) leaves it unanswered.
//!
//! Only the finest regions are downloaded: not a parent (England, of its
//! counties), and not a collection that spans several of them (the Alps,
//! Britain and Ireland). A box in the gap between two counties (the Thames
//! estuary, between Essex and Kent) is left unanswered rather than costing a
//! country's file.

use anyhow::{Context, Result};
use geo::{
    Area, BooleanOps, BoundingRect, Contains, InteriorPoint, Intersects, LineString, MultiPolygon,
    Polygon, Rect,
};
use serde_json::Value;

use crate::osm_mirror::Bbox;

/// The widest uncovered piece a held box may keep, in metres: the slivers
/// between neighbouring polygons on London's west edge measured 5 by 10 m.
pub const SLIVER_M: f64 = 25.0;

/// Does `union` hold `target` but for slivers? A piece's width is its area
/// over its length, so a strip along a whole border is as narrow as it is.
fn holds(union: &MultiPolygon<f64>, target: &Polygon<f64>) -> bool {
    let left = MultiPolygon(vec![target.clone()]).difference(union);
    left.0.iter().all(|piece| {
        piece.bounding_rect().is_none_or(|r| {
            let k = ((r.min().y + r.max().y) / 2.0).to_radians().cos();
            let h = (r.max().y - r.min().y) * 111_000.0;
            let w = (r.max().x - r.min().x) * 111_000.0 * k;
            let area_m2 = piece.unsigned_area() * 111_000.0 * 111_000.0 * k;
            let length = h.hypot(w);
            length == 0.0 || area_m2 / length < SLIVER_M
        })
    })
}

/// Where Geofabrik publishes its index of regions.
pub const INDEX_URL: &str = "https://download.geofabrik.de/index-v1.json";

/// One Geofabrik region.
#[derive(Debug, Clone)]
pub struct Region {
    pub id: String,
    pub pbf_url: String,
    shape: MultiPolygon<f64>,
    bounds: Rect<f64>,
    /// In square degrees: the order regions are tried in, as a smaller polygon
    /// is a smaller download.
    area: f64,
}

fn ring(v: &Value) -> Option<LineString<f64>> {
    let pts: Option<Vec<(f64, f64)>> = v
        .as_array()?
        .iter()
        .map(|p| Some((p.get(0)?.as_f64()?, p.get(1)?.as_f64()?)))
        .collect();
    Some(LineString::from(pts?))
}

fn polygon(v: &Value) -> Option<Polygon<f64>> {
    let rings = v.as_array()?;
    let outer = ring(rings.first()?)?;
    let holes: Option<Vec<LineString<f64>>> = rings[1..].iter().map(ring).collect();
    Some(Polygon::new(outer, holes?))
}

/// The regions in Geofabrik's index that are downloaded: each with a
/// `.osm.pbf` and a polygon, and neither a parent nor a collection.
pub fn parse_index(json: &str) -> Result<Vec<Region>> {
    let all = parse_all(json)?;
    let parents: std::collections::HashSet<&str> =
        all.iter().filter_map(|(_, p)| p.as_deref()).collect();
    let leaves: Vec<&Region> = all
        .iter()
        .filter(|(r, _)| !parents.contains(r.id.as_str()))
        .map(|(r, _)| r)
        .collect();
    let inner: Vec<Option<geo::Point<f64>>> =
        leaves.iter().map(|r| r.shape.interior_point()).collect();
    Ok(leaves
        .iter()
        .enumerate()
        .filter(|(i, r)| {
            // A collection holds the middle of two or more others; a region
            // with an enclave (Brandenburg round Berlin) holds one.
            let held = inner
                .iter()
                .enumerate()
                .filter(|(j, p)| {
                    j != i && p.is_some_and(|p| r.bounds.intersects(&p) && r.shape.contains(&p))
                })
                .count();
            held < 2
        })
        .map(|(_, r)| (*r).clone())
        .collect())
}

/// Every region in the index with a file and a polygon, and its parent's id.
fn parse_all(json: &str) -> Result<Vec<(Region, Option<String>)>> {
    let v: Value = serde_json::from_str(json).context("the Geofabrik index is not JSON")?;
    let features = v
        .get("features")
        .and_then(Value::as_array)
        .context("the Geofabrik index has no features")?;
    Ok(features
        .iter()
        .filter_map(|f| {
            let p = f.get("properties")?;
            let id = p.get("id")?.as_str()?.to_string();
            let parent = p.get("parent").and_then(Value::as_str).map(str::to_string);
            let pbf_url = p.get("urls")?.get("pbf")?.as_str()?.to_string();
            let g = f.get("geometry")?;
            let coords = g.get("coordinates")?;
            let shape = match g.get("type")?.as_str()? {
                "Polygon" => MultiPolygon(vec![polygon(coords)?]),
                "MultiPolygon" => MultiPolygon(
                    coords
                        .as_array()?
                        .iter()
                        .map(polygon)
                        .collect::<Option<Vec<_>>>()?,
                ),
                _ => return None,
            };
            let bounds = shape.bounding_rect()?;
            let area = shape.unsigned_area();
            Some((
                Region {
                    id,
                    pbf_url,
                    shape,
                    bounds,
                    area,
                },
                parent,
            ))
        })
        .collect())
}

fn rect_of(b: &Bbox) -> Rect<f64> {
    Rect::new((b.min_lon, b.min_lat), (b.max_lon, b.max_lat))
}

/// The regions whose files together hold `b` whole: the smallest that touch it,
/// added until their union contains it, then any that the rest made redundant
/// dropped. `None` when no set of regions contains it.
pub fn cover(regions: &[Region], b: &Bbox) -> Option<Vec<usize>> {
    let rect = rect_of(b);
    let target = rect.to_polygon();
    let mut touching: Vec<usize> = regions
        .iter()
        .enumerate()
        .filter(|(_, r)| r.bounds.intersects(&rect) && r.shape.intersects(&target))
        .map(|(i, _)| i)
        .collect();
    touching.sort_by(|a, b| regions[*a].area.total_cmp(&regions[*b].area));
    let union_of = |ix: &[usize]| -> MultiPolygon<f64> {
        ix.iter()
            .fold(MultiPolygon(vec![]), |acc, i| acc.union(&regions[*i].shape))
    };
    let mut chosen: Vec<usize> = Vec::new();
    let mut acc: MultiPolygon<f64> = MultiPolygon(vec![]);
    for i in touching {
        chosen.push(i);
        acc = acc.union(&regions[i].shape);
        if holds(&acc, &target) {
            // Drop what the rest already holds, trying the largest first: it is
            // the largest download, and once it is needed the small ones tried
            // before it may not be.
            let mut k = chosen.len();
            while k > 0 {
                k -= 1;
                let rest: Vec<usize> = chosen
                    .iter()
                    .enumerate()
                    .filter(|(j, _)| *j != k)
                    .map(|(_, x)| *x)
                    .collect();
                if !rest.is_empty() && holds(&union_of(&rest), &target) {
                    chosen = rest;
                    k = chosen.len();
                }
            }
            return Some(chosen);
        }
    }
    None
}
