//! `backend::osm_regions`: which extracts hold a box whole.

use backend::osm_mirror::Bbox;
use backend::osm_regions::{cover, parse_index};
use serde_json::json;

fn square(id: &str, lon0: f64, lat0: f64, size: f64) -> serde_json::Value {
    let (lon1, lat1) = (lon0 + size, lat0 + size);
    json!({
        "type": "Feature",
        "properties": { "id": id, "urls": { "pbf": format!("https://example.test/{id}.osm.pbf") } },
        "geometry": { "type": "MultiPolygon", "coordinates": [[[
            [lon0, lat0], [lon1, lat0], [lon1, lat1], [lon0, lat1], [lon0, lat0]
        ]]] }
    })
}

fn bbox(min_lon: f64, min_lat: f64, max_lon: f64, max_lat: f64) -> Bbox {
    Bbox {
        min_lat,
        max_lat,
        min_lon,
        max_lon,
    }
}

fn ids(regions: &[backend::osm_regions::Region], ix: Option<Vec<usize>>) -> Option<Vec<String>> {
    ix.map(|v| {
        let mut out: Vec<String> = v.iter().map(|i| regions[*i].id.clone()).collect();
        out.sort();
        out
    })
}

fn child(mut f: serde_json::Value, parent: &str) -> serde_json::Value {
    f["properties"]["parent"] = json!(parent);
    f
}

/// Two counties side by side inside a country: a box in one is that county's
/// file, a box across the border is both counties'. The country is never
/// downloaded, nor a collection spanning the counties: a box only they hold is
/// no file's.
#[test]
fn a_box_is_held_by_the_finest_regions_that_contain_it() {
    let index = json!({ "type": "FeatureCollection", "features": [
        square("country", 0.0, 0.0, 4.0),
        child(square("west", 0.0, 0.0, 2.0), "country"),
        child(square("east", 2.0, 0.0, 2.0), "country"),
        child(square("collection", -1.0, -1.0, 6.0), "continent"),
        child(square("enclave", 10.0, 10.0, 1.0), "country"),
        child(square("around", 9.0, 9.0, 3.0), "country"),
    ]})
    .to_string();
    let regions = parse_index(&index).expect("parses");
    let mut kept: Vec<&str> = regions.iter().map(|r| r.id.as_str()).collect();
    kept.sort_unstable();
    // A region round one enclave is kept; one spanning two is a collection.
    assert_eq!(kept, ["around", "east", "enclave", "west"]);
    let one = |b: Bbox| ids(&regions, cover(&regions, &b));
    assert_eq!(one(bbox(0.5, 0.5, 1.0, 1.0)), Some(vec!["west".into()]));
    assert_eq!(
        one(bbox(1.5, 0.5, 2.5, 1.0)),
        Some(vec!["east".into(), "west".into()])
    );
    assert_eq!(one(bbox(1.5, 1.5, 2.5, 2.5)), None);
    assert_eq!(one(bbox(9.2, 9.2, 9.5, 9.5)), Some(vec!["around".into()]));
}

/// Two regions a few metres apart hold a box across the sliver between them;
/// a gap of a kilometre does not.
#[test]
fn a_sliver_between_regions_is_no_gap() {
    let index = json!({ "type": "FeatureCollection", "features": [
        square("west", 0.0, 0.0, 1.0),
        square("east", 1.000_05, 0.0, 1.0),
        square("far", 3.0, 0.0, 1.0),
        square("farther", 4.01, 0.0, 1.0),
    ]})
    .to_string();
    let regions = parse_index(&index).expect("parses");
    let one = |b: Bbox| ids(&regions, cover(&regions, &b));
    assert_eq!(
        one(bbox(0.9, 0.4, 1.1, 0.6)),
        Some(vec!["east".into(), "west".into()])
    );
    assert_eq!(one(bbox(3.9, 0.4, 4.1, 0.6)), None);
}

/// A region without a file or a polygon is not one.
#[test]
fn an_index_entry_without_a_file_is_skipped() {
    let index = json!({ "type": "FeatureCollection", "features": [
        square("ok", 0.0, 0.0, 1.0),
        { "type": "Feature", "properties": { "id": "nofile", "urls": {} },
          "geometry": square("x", 0.0, 0.0, 1.0)["geometry"] },
    ]})
    .to_string();
    let regions = parse_index(&index).expect("parses");
    assert_eq!(
        regions.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(),
        ["ok"]
    );
}
