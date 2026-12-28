//! What a learned place is called, over the wire: a new `BackendEntry` arm can link
//! against a stale archive and reply "unknown op" at runtime.

use backend::lean::{MineStay, WirePriorEvent, mine_cluster};

/// One landmark as `lean::shape_landmarks` returns it: `distanceM` as a bit
/// string (the Rust wrapper renames Lean's `distanceMBits`, which `parsePoi`
/// and the fold read as `distanceM`). Fixtures follow the producer, not what the
/// consumer happens to accept.
fn lm(name: &str, ty: &str, subtype: &str, dist: f64) -> serde_json::Value {
    serde_json::json!({
        "name": name,
        "type": ty,
        "subtype": subtype,
        "distanceM": backend::fold_payload::bits(dist),
        "enclosing": false,
    })
}

const FIRST: i64 = 1_700_000_000;
const DAY: i64 = 86_400;

fn stay(day: i64, duration_sec: i64, landmarks: Vec<serde_json::Value>) -> MineStay {
    MineStay {
        start_ts: FIRST + day * DAY,
        end_ts: FIRST + day * DAY + duration_sec,
        local_hour: 10,
        duration_sec,
        samples: vec![(0, 600), (0, 630)],
        landmarks: serde_json::Value::Array(landmarks),
    }
}

/// So many mornings in cafés, a day each, before the first stay.
fn mornings(n: i64) -> Vec<WirePriorEvent> {
    (1..=n)
        .map(|k| WirePriorEvent {
            subtype: "cafe".into(),
            start_unix: FIRST - k * DAY,
            dwell: 2,
            hour: 10,
            weight_bits: backend::fold_payload::bits(1.0),
        })
        .collect()
}

fn init() {
    backend::lean::init().expect("Lean runtime");
}

/// The old vote took the nearest shop; the timeline goes by the kinds of place he visits.
#[test]
fn a_place_is_called_what_the_timeline_calls_his_stays_there() {
    init();
    let near = || {
        vec![
            lm("Corner Bakery", "shop", "bakery", 12.0),
            lm("Corner Cafe", "amenity", "cafe", 14.0),
        ]
    };
    let out = mine_cluster(
        &[stay(0, 3600, near()), stay(1, 3600, near())],
        &mornings(40),
    )
    .expect("mineCluster answers");
    assert_eq!(out.amenity_label.as_deref(), Some("Corner Cafe"));
    assert_eq!(out.amenity_kind.as_deref(), Some("cafe"));
}

#[test]
fn no_name_for_a_place_he_mostly_spends_on_the_street() {
    init();
    let cafe = lm("Corner Cafe", "amenity", "cafe", 10.0);
    let out = mine_cluster(
        &[stay(0, 3600, vec![cafe]), stay(1, 3600, vec![])],
        &mornings(40),
    )
    .expect("mineCluster answers");
    assert_eq!(out.amenity_label, None);
    assert_eq!(out.amenity_kind, None);
}
