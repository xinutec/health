//! `backend::osm_relay`: what a device's answer must be to reach the mirror.

use std::io::Write;

use backend::osm_mirror::{Bbox, elements_off_box};
use backend::osm_relay::{MAX_UNPACKED_BYTES, unpack};
use serde_json::json;

const BOX: Bbox = Bbox {
    min_lat: 51.50,
    max_lat: 51.51,
    min_lon: -0.13,
    max_lon: -0.12,
};

fn gz(bytes: &[u8]) -> Vec<u8> {
    let mut e = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    e.write_all(bytes).expect("gzip writes");
    e.finish().expect("gzip finishes")
}

/// A node inside and a way that enters the box answer it; a node elsewhere is
/// an answer to another question.
#[test]
fn an_answer_answers_its_box() {
    let inside = json!({ "elements": [
        { "type": "node", "id": 1, "lat": 51.505, "lon": -0.125 },
        { "type": "way", "id": 2, "geometry": [
            { "lat": 51.49, "lon": -0.125 }, { "lat": 51.505, "lon": -0.125 } ] },
    ]})
    .to_string();
    assert_eq!(elements_off_box(&inside, &BOX).expect("reads"), 0);
    let elsewhere = json!({ "elements": [
        { "type": "node", "id": 1, "lat": 48.9, "lon": 8.27 },
        { "type": "way", "id": 2, "geometry": [ { "lat": 48.9, "lon": 8.27 } ] },
    ]})
    .to_string();
    assert_eq!(elements_off_box(&elsewhere, &BOX).expect("reads"), 2);
    // An empty area answers too.
    assert_eq!(
        elements_off_box(r#"{"elements":[]}"#, &BOX).expect("reads"),
        0
    );
}

/// A timed-out query answers 200 and says so in `remark`: not an answer.
#[test]
fn a_timed_out_answer_does_not_read() {
    let body = json!({ "elements": [], "remark": "runtime error: Query timed out" }).to_string();
    assert!(elements_off_box(&body, &BOX).is_err());
}

/// The device's gzip unpacks to the body it sent; what is not gzip does not.
#[test]
fn an_answer_unpacks() {
    let body = r#"{"elements":[]}"#;
    assert_eq!(unpack(&gz(body.as_bytes())).expect("unpacks"), body);
    assert!(unpack(body.as_bytes()).is_err());
}

/// An answer past the cap is refused before it is held whole.
#[test]
fn an_answer_past_the_cap_is_refused() {
    let big = vec![b' '; usize::try_from(MAX_UNPACKED_BYTES).expect("fits") + 2];
    assert!(unpack(&gz(&big)).is_err());
}

/// A banned address is answered 200 with only an `error`: a refusal, never an
/// empty area. An answer leads with `version`, even one that holds `error` text.
#[test]
fn a_ban_is_a_refusal_not_an_empty_area() {
    let ban = r#"{"error": "Your queries are permanently banned from overpass-api.de."}"#;
    assert_eq!(
        backend::overpass::refusal(ban).as_deref(),
        Some("Your queries are permanently banned from overpass-api.de.")
    );
    assert!(backend::overpass::elements(ban).is_err());
    assert!(elements_off_box(ban, &BOX).is_err());
    let answer = json!({ "version": 0.6, "elements": [
        { "type": "node", "id": 1, "lat": 51.505, "lon": -0.125, "tags": { "error": "x" } } ]})
    .to_string();
    assert_eq!(backend::overpass::refusal(&answer), None);
    assert_eq!(
        backend::overpass::elements(&answer).expect("reads").len(),
        1
    );
}
