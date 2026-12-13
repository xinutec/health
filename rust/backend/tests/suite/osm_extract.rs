//! `backend::osm_extract` on a real cut of central London
//! (`fixtures/osm/trafalgar.osm.pbf`: OpenStreetMap data round Trafalgar
//! Square, cut with osmium from Geofabrik's Greater London extract).

use std::path::PathBuf;

use backend::osm_extract::{BoxQuestion, answer};
use backend::osm_mirror::{Bbox, tag_filters};

fn fixture() -> PathBuf {
    PathBuf::from(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/osm/trafalgar.osm.pbf"
    ))
}

const SQUARE: Bbox = Bbox {
    min_lat: 51.5070,
    max_lat: 51.5085,
    min_lon: -0.1290,
    max_lon: -0.1270,
};

fn touches(b: &Bbox, pts: &[(f64, f64)]) -> bool {
    let inside = |p: &(f64, f64)| {
        p.0 >= b.min_lat && p.0 <= b.max_lat && p.1 >= b.min_lon && p.1 <= b.max_lon
    };
    // Coarse: a vertex inside, or a segment whose own box overlaps this one.
    pts.iter().any(inside)
        || pts.windows(2).any(|w| {
            let (la0, la1) = (w[0].0.min(w[1].0), w[0].0.max(w[1].0));
            let (lo0, lo1) = (w[0].1.min(w[1].1), w[0].1.max(w[1].1));
            la0 <= b.max_lat && la1 >= b.min_lat && lo0 <= b.max_lon && lo1 >= b.min_lon
        })
}

/// A road box: Trafalgar Square's own way, whole, among ways each touching the
/// box, in id order with their tags sorted, as Overpass answers.
#[test]
fn a_road_box_holds_the_square_whole() {
    let q = vec![BoxQuestion {
        bucket: "highway".into(),
        bbox: SQUARE,
    }];
    let a = answer(&fixture(), &q, &[], &[]).expect("reads");
    let els: Vec<_> = a.boxes[0]
        .iter()
        .map(|i| &a.elements[*i as usize])
        .collect();
    assert!(els.len() > 20, "{} roads", els.len());
    assert_eq!(a.incomplete_ways, 0);
    let ids: Vec<i64> = els.iter().map(|e| e.id.expect("an id").0).collect();
    assert!(ids.windows(2).all(|w| w[0] < w[1]), "by id");
    let square = els
        .iter()
        .find(|e| e.id.map(|i| i.0) == Some(4_369_049))
        .expect("Trafalgar Square's way");
    assert_eq!(
        square.tags.get("name").and_then(|v| v.as_str()),
        Some("Trafalgar Square")
    );
    let filters = tag_filters("highway", &[]).expect("filters");
    for e in &els {
        assert_eq!(e.kind.as_deref(), Some("way"));
        let g: Vec<(f64, f64)> = e
            .geometry
            .as_ref()
            .expect("geometry")
            .iter()
            .map(|p| {
                let p = p.as_ref().expect("a vertex");
                (p.lat, p.lon)
            })
            .collect();
        assert!(g.len() >= 2);
        assert!(touches(&SQUARE, &g), "way {:?} is off the box", e.id);
        let keys: Vec<&String> = e.tags.keys().collect();
        assert!(keys.windows(2).all(|w| w[0] <= w[1]), "tags sorted");
        let tag = |k: &str| e.tags.get(k).and_then(|v| v.as_str());
        assert!(filters.iter().any(|f| f.matches("way", tag)));
    }
}

/// A landmark box answers named venues as nodes inside it; a box off the file
/// answers nothing.
#[test]
fn a_venue_box_answers_nodes_inside_it() {
    let far = Bbox {
        min_lat: 48.0,
        max_lat: 48.1,
        min_lon: 2.0,
        max_lon: 2.1,
    };
    let q = vec![
        BoxQuestion {
            bucket: "landmark".into(),
            bbox: SQUARE,
        },
        BoxQuestion {
            bucket: "landmark".into(),
            bbox: far,
        },
    ];
    let a = answer(&fixture(), &q, &[], &[]).expect("reads");
    let nodes: Vec<_> = a.boxes[0]
        .iter()
        .map(|i| &a.elements[*i as usize])
        .filter(|e| e.kind.as_deref() == Some("node"))
        .collect();
    assert!(!nodes.is_empty());
    for n in nodes {
        let (lat, lon) = (n.lat.expect("lat"), n.lon.expect("lon"));
        assert!((SQUARE.min_lat..=SQUARE.max_lat).contains(&lat));
        assert!((SQUARE.min_lon..=SQUARE.max_lon).contains(&lon));
    }
    assert!(a.boxes[1].is_empty());
}

/// The filters render the Overpass query the mirror has always sent.
#[test]
fn the_filters_render_the_query_overpass_was_sent() {
    let r: Vec<String> = tag_filters("railway", &[])
        .expect("railway")
        .iter()
        .map(|f| f.render())
        .collect();
    assert_eq!(
        r,
        [
            r#"node["railway"~"^(station|subway_entrance|halt|stop|tram_stop)$"]"#,
            r#"way["railway"~"^(rail|subway|light_rail|tram|narrow_gauge)$"]"#,
        ]
    );
    let venue = vec![("building".to_string(), vec!["hotel".to_string()])];
    let l: Vec<String> = tag_filters("landmark", &venue)
        .expect("landmark")
        .iter()
        .map(|f| f.render())
        .collect();
    assert_eq!(
        l,
        [
            r#"node["amenity"]"#,
            r#"node["shop"]"#,
            r#"node["tourism"]"#,
            r#"node["leisure"]"#,
            r#"way["amenity"]"#,
            r#"way["shop"]"#,
            r#"way["tourism"]"#,
            r#"way["leisure"]"#,
            r#"node["building"~"^(hotel)$"]["name"]"#,
            r#"way["building"~"^(hotel)$"]["name"]"#,
        ]
    );
}
