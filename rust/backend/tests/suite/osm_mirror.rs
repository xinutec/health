//! The base mirror's write half: bucketing, box sizing and the filters. A bucket
//! disagreeing with existing rows fills the mirror with rows the reader's
//! `feature_type` filter never selects.

use backend::osm_mirror::{
    BUCKETS, Element, Feature, LatLon, OsmId, bucket_of, fetch_bbox_around, half_width_for,
    parse_element, parse_queue_key, queue_key, queue_kind, tag_filters,
};
use serde_json::json;

/// The list the fetch asks Lean for, asked the same way.
fn venue() -> Vec<(String, Vec<String>)> {
    backend::lean::venue_tags().expect("lean answers venuetags")
}
/// An element written as JSON, as the extract reader would give it.
fn parse(el: &serde_json::Value) -> Option<Feature> {
    let number = |v: &serde_json::Value, k: &str| v[k].as_f64();
    parse_element(
        &Element {
            kind: el["type"].as_str().map(str::to_string),
            id: el["id"].as_i64().map(OsmId),
            lat: number(el, "lat"),
            lon: number(el, "lon"),
            tags: el["tags"].as_object().cloned().unwrap_or_default(),
            geometry: el["geometry"].as_array().map(|g| {
                g.iter()
                    .map(|v| {
                        Some(LatLon {
                            lat: number(v, "lat")?,
                            lon: number(v, "lon")?,
                        })
                    })
                    .collect()
            }),
        },
        &venue(),
    )
}
/// Does the bucket's fetch ask for a way with these tags?
fn asks_for(bucket: &str, tags: &serde_json::Value) -> bool {
    tag_filters(bucket, &venue())
        .expect("a known bucket")
        .iter()
        .any(|f| f.matches("way", |k| tags.get(k).and_then(serde_json::Value::as_str)))
}

/// The precedence is the rule. A way carrying both tags buckets under the
/// first match, and railway beats highway because the rail signal is rarer.
#[test]
fn railway_wins_over_highway_on_an_element_carrying_both() {
    let el = json!({
        "type": "way", "id": 7,
        "tags": {"highway": "service", "railway": "rail"},
        "geometry": [{"lat": 51.5, "lon": -0.1}, {"lat": 51.6, "lon": -0.2}],
    });
    let f = parse(&el).expect("bucketed");
    assert_eq!(f.feature_type, "railway");
    assert_eq!(f.subtype.as_deref(), Some("rail"));
}

/// A building that is also a venue was already caught by an earlier rule; only
/// a plain one falls through. Without this the landmark bucket loses every
/// shop that happens to have a footprint.
#[test]
fn a_shop_with_a_footprint_stays_a_landmark() {
    let outline = [
        json!({"lat": 51.5, "lon": -0.1}),
        json!({"lat": 51.5, "lon": -0.2}),
    ];
    let venue = json!({
        "type": "way", "id": 1,
        "tags": {"building": "yes", "shop": "bakery"},
        "geometry": outline,
    });
    let plain = json!({
        "type": "way", "id": 2,
        "tags": {"building": "yes"},
        "geometry": outline,
    });
    assert_eq!(parse(&venue).expect("venue").feature_type, "landmark");
    assert_eq!(parse(&plain).expect("plain").feature_type, "building");
}

/// A named `building=hotel` is a venue even without a venue tag, or the stay
/// inside is named after its neighbour. Unnamed, or a named block of flats, it
/// stays a footprint.
#[test]
fn a_named_hotel_building_is_a_landmark() {
    let outline = [
        json!({"lat": 43.3, "lon": -1.9}),
        json!({"lat": 43.3, "lon": -1.91}),
    ];
    let el = |id: i64, tags: serde_json::Value| json!({"type": "way", "id": id, "tags": tags, "geometry": outline});
    let hotel = parse(&el(1, json!({"building": "hotel", "name": "The Hotel"}))).expect("hotel");
    assert_eq!(hotel.feature_type, "landmark");
    assert_eq!(hotel.subtype.as_deref(), Some("hotel"));
    assert_eq!(hotel.name.as_deref(), Some("The Hotel"));
    for tags in [
        json!({"building": "hotel"}),
        json!({"building": "apartments", "name": "Some Flats"}),
    ] {
        assert_eq!(
            parse(&el(2, tags)).expect("building").feature_type,
            "building"
        );
    }
    // …and the landmark fetch asks for them, or a box fetched for places
    // would never hold one.
    assert!(asks_for(
        "landmark",
        &json!({"building": "hotel", "name": "The Hotel"})
    ));
    assert!(!asks_for("landmark", &json!({"building": "hotel"})));
}

/// A named beach is a place (La Concha): `natural=` is no venue rule, so
/// without the venue tag it would not be kept at all. An unnamed beach, or a
/// named wood, is not.
#[test]
fn a_named_beach_is_a_landmark() {
    let outline = [
        json!({"lat": 43.31, "lon": -1.99}),
        json!({"lat": 43.32, "lon": -1.98}),
    ];
    let el = |tags: serde_json::Value| json!({"type": "way", "id": 9, "tags": tags, "geometry": outline});
    let beach = parse(&el(json!({"natural": "beach", "name": "La Concha"}))).expect("beach");
    assert_eq!(
        (beach.feature_type.as_str(), beach.subtype.as_deref()),
        ("landmark", Some("beach"))
    );
    assert!(parse(&el(json!({"natural": "beach"}))).is_none());
    assert!(parse(&el(json!({"natural": "wood", "name": "A Wood"}))).is_none());
    assert!(asks_for(
        "landmark",
        &json!({"natural": "beach", "name": "La Concha"})
    ));
    assert!(!asks_for("landmark", &json!({"natural": "beach"})));
}

/// Nodes only. A way tagged `highway=bus_stop` is not a stop, and letting one
/// into `transit_stop` would put a line in a bucket the bus/car discriminator
/// reads as point evidence.
#[test]
fn a_bus_stop_node_is_furniture_and_a_bus_stop_way_is_not() {
    let node = json!({"type": "node", "id": 3, "lat": 51.5, "lon": -0.1,
                      "tags": {"highway": "bus_stop"}});
    let way = json!({"type": "way", "id": 4, "tags": {"highway": "bus_stop"},
                     "geometry": [{"lat": 51.5, "lon": -0.1}, {"lat": 51.6, "lon": -0.2}]});
    assert_eq!(parse(&node).expect("node").feature_type, "transit_stop");
    assert_eq!(parse(&way).expect("way").feature_type, "highway");
}

/// `ref` is the fallback and it names the motorways. The A41 carries no
/// `name`; without this every trunk road in the mirror is anonymous.
#[test]
fn a_way_with_only_a_ref_is_named_by_it() {
    let el = json!({"type": "way", "id": 5, "tags": {"highway": "trunk", "ref": "A41"},
                    "geometry": [{"lat": 51.5, "lon": -0.1}, {"lat": 51.6, "lon": -0.2}]});
    assert_eq!(parse(&el).expect("named").name.as_deref(), Some("A41"));
}

/// A one-vertex way is not a LINESTRING. MariaDB rejects the whole 500-row
/// batch for one of these, so it has to be dropped here.
#[test]
fn a_way_with_one_vertex_is_dropped() {
    let el = json!({"type": "way", "id": 6, "tags": {"highway": "service"},
                    "geometry": [{"lat": 51.5, "lon": -0.1}]});
    assert_eq!(parse(&el), None);
}

/// WKT is `lon lat`. Swapped, distances come out wrong and entirely plausible.
#[test]
fn wkt_is_written_longitude_first() {
    let node = json!({"type": "node", "id": 8, "lat": 51.5, "lon": -0.1,
                      "tags": {"amenity": "cafe"}});
    assert_eq!(parse(&node).expect("node").geom_wkt, "POINT(-0.1 51.5)");
    let way = json!({"type": "way", "id": 9, "tags": {"waterway": "river"},
                     "geometry": [{"lat": 51.5, "lon": -0.1}, {"lat": 51.6, "lon": -0.2}]});
    assert_eq!(
        parse(&way).expect("way").geom_wkt,
        "LINESTRING(-0.1 51.5,-0.2 51.6)"
    );
}

/// An element with no tag we bucket is not an error.
#[test]
fn an_untagged_element_is_skipped_rather_than_failing() {
    assert_eq!(
        parse(&json!({"type": "node", "id": 10, "lat": 1.0, "lon": 2.0})),
        None
    );
    assert_eq!(
        parse(&json!({"type": "relation", "id": 11, "tags": {"highway": "x"}})),
        None
    );
}

#[test]
fn every_bucket_has_its_filters_and_no_other_name_has() {
    assert!(tag_filters("not_a_bucket", &venue()).is_none());
    for bucket in BUCKETS {
        assert!(
            tag_filters(bucket, &venue()).is_some(),
            "{bucket} has no filter"
        );
    }
}

/// The box is sized to the question: `osm_covered` needs the search disc inside
/// one box, or the area is re-queued forever. The golden days' walk disc
/// reaches 1832 m.
#[test]
fn a_box_is_never_narrower_than_the_question_that_provoked_it() {
    for radius in [50.0, 369.0, 940.0, 1832.0] {
        for bucket in ["highway", "building"] {
            let w = half_width_for(bucket, radius).expect("inside the cap");
            assert!(w >= radius, "{bucket} r={radius} got {w}");
        }
    }
}

/// The old box sizes survive as floors: a 50 m question still fetches a
/// neighbourhood, so one box answers the next street too.
#[test]
fn a_small_question_still_fetches_the_typescripts_box() {
    assert_eq!(half_width_for("highway", 50.0).expect("ok"), 5000.0);
    assert_eq!(half_width_for("building", 50.0).expect("ok"), 500.0);
}

/// Refused, not under-fetched. Silently fetching less would write a coverage
/// row that does not answer the question it was written for.
#[test]
fn a_question_past_the_cap_is_refused_and_says_why() {
    let e = half_width_for("building", 9_000.0).expect_err("past the building cap");
    let msg = e.to_string();
    assert!(msg.contains("cap"), "{msg}");
    assert!(msg.contains("re-queued"), "{msg}");
    assert!(half_width_for("highway", 9_000.0).is_ok());
}

/// The box is centred on the point and symmetric in metres, so the longitude
/// half-width is wider in degrees than the latitude one at London's latitude.
#[test]
fn the_box_is_centred_and_wider_in_longitude_degrees() {
    let b = fetch_bbox_around(51.5, -0.1, 5000.0);
    assert!((b.min_lat + b.max_lat) / 2.0 - 51.5 < 1e-9);
    assert!((b.min_lon + b.max_lon) / 2.0 + 0.1 < 1e-9);
    let d_lat = b.max_lat - b.min_lat;
    let d_lon = b.max_lon - b.min_lon;
    assert!(d_lon > d_lat, "lat {d_lat} lon {d_lon}");
}

/// The key is the question, at full precision. A rounded one records a
/// decline against a question nobody asks, and the real one is then answered.
#[test]
fn a_queue_key_round_trips_at_full_precision() {
    let (lat, lon, r) = (51.656_213_71, -0.396_481_27, 1832.0);
    assert_eq!(
        parse_queue_key(&queue_key(lat, lon, r)),
        Some((lat, lon, r))
    );
}

#[test]
fn a_key_that_is_not_three_numbers_is_refused() {
    assert_eq!(parse_queue_key("51.5|-0.1"), None);
    assert_eq!(parse_queue_key("51.5|-0.1|50|7"), None);
    assert_eq!(parse_queue_key("51.5|here|50"), None);
}

/// Namespaced, so the map kinds cannot be confused with the geocode
/// drain's `nominatim_z<n>` rows in the same table.
#[test]
fn a_kind_round_trips_and_a_geocode_kind_is_not_one_of_ours() {
    for bucket in BUCKETS {
        assert_eq!(bucket_of(&queue_kind(bucket)), Some(bucket));
    }
    assert_eq!(bucket_of("nominatim_z16"), None);
    assert_eq!(bucket_of("osm_not_a_bucket"), None);
}

mod venue_vocab {
    use backend::osm_mirror::{VOCAB_BUCKET, venue_vocab, vocab_for};

    fn tags(spec: &[(&str, &[&str])]) -> Vec<(String, Vec<String>)> {
        spec.iter()
            .map(|(k, vs)| (k.to_string(), vs.iter().map(|v| v.to_string()).collect()))
            .collect()
    }

    /// The same list names the same vocabulary on every run and every host.
    #[test]
    fn stable_and_sixteen_hex_digits() {
        let a = venue_vocab(&tags(&[("building", &["hotel"]), ("natural", &["beach"])]));
        let b = venue_vocab(&tags(&[("building", &["hotel"]), ("natural", &["beach"])]));
        assert_eq!(a, b);
        assert_eq!(a.len(), 16);
        assert!(a.chars().all(|c| c.is_ascii_hexdigit()), "{a}");
    }

    /// Adding a tag, or a value under a tag, is a new vocabulary: the boxes
    /// fetched before it hold none of its features.
    #[test]
    fn a_new_tag_or_value_is_a_new_vocabulary() {
        let base = venue_vocab(&tags(&[("building", &["hotel"])]));
        assert_ne!(
            base,
            venue_vocab(&tags(&[("building", &["hotel", "train_station"])]))
        );
        assert_ne!(
            base,
            venue_vocab(&tags(&[("building", &["hotel"]), ("natural", &["beach"])]))
        );
        assert_ne!(venue_vocab(&tags(&[])), base);
    }

    /// Landmark boxes carry the venue vocabulary and road boxes the road
    /// filter's version; no other bucket's do.
    #[test]
    fn landmark_and_road_boxes_are_keyed() {
        use backend::osm_mirror::{ROAD_BUCKET, ROAD_VOCAB, superseded_box_is_held};
        assert_eq!(vocab_for(VOCAB_BUCKET, "abc"), Some("abc"));
        assert_eq!(vocab_for(ROAD_BUCKET, "abc"), Some(ROAD_VOCAB));
        assert_eq!(vocab_for("building", "abc"), None);
        // An older road box is read while it is refreshed; an older landmark
        // box is not read at all.
        assert!(superseded_box_is_held(ROAD_BUCKET));
        assert!(!superseded_box_is_held(VOCAB_BUCKET));
    }

    /// The road filter and its version move together: a change to what a road
    /// fetch asks for must bump `ROAD_VOCAB`, or the boxes filed under the old
    /// filter keep counting as fresh and are never refreshed.
    #[test]
    fn the_road_filter_is_its_version() {
        use backend::osm_mirror::{ROAD_VOCAB, tag_filters};
        let roads = tag_filters("highway", &[]).expect("the road filter");
        let asked: Vec<String> = roads
            .iter()
            .map(|f| {
                format!(
                    "{} {}={}",
                    f.kind,
                    f.key,
                    f.values.as_deref().unwrap_or(&[]).join("|")
                )
            })
            .collect();
        assert_eq!(
            (ROAD_VOCAB, asked),
            (
                "roads-2",
                vec![
                    "way highway=motorway|trunk|primary|secondary|tertiary|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link|residential|living_street|service|unclassified|footway|cycleway|path|pedestrian|steps|bridleway|track"
                        .to_string()
                ]
            )
        );
    }
}
