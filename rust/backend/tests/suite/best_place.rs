//! The `bestplace` mode, one naming asked as the fold asks it (`LEAN_DUMP_DIR`), and
//! its caller, so that it stays reachable.

use backend::lean;
use serde_json::{Value, json};

/// The name, the rule and the probability of an hour near these venues, his habits
/// twenty visits to cafés at ten.
fn asked(landmarks: Value) -> (Option<String>, Option<String>, Option<f64>) {
    lean::init().expect("the Lean runtime must start");
    let at_ten: Vec<u32> = (0..24).map(|h| if h == 10 { 20 } else { 0 }).collect();
    let req = json!({
        "mode": "bestplace",
        "landmarks": landmarks,
        "geocode": {
            "18": {"displayName": "1, High Street", "type": "house", "category": "building",
                   "address": {"houseNumber": "1", "road": "High Street"}},
            "16": Value::Null,
        },
        "samples": (0..60).map(|m| json!([1, 600 + m])).collect::<Vec<_>>(),
        "stay": {"startUnix": 0, "endUnix": 3600, "localHour": 10},
        "habits": {
            "bySubtype": [["cafe", {"visits": 20, "dwell": [0, 0, 20, 0], "hours": at_ten}]],
            "totalVisits": 20,
        },
        "slept": false,
    });
    let reply = lean::serve(&req.to_string()).expect("the mode answers");
    let v: Value = serde_json::from_str(&reply).expect("the reply parses");
    let text = |k: &str| v[k].as_str().map(str::to_string);
    (text("label"), text("source"), v["share"].as_f64())
}

#[test]
fn a_stay_is_at_the_venue_his_habits_make_likelier_than_not() {
    let (label, source, share) = asked(json!([
        {"name": "Bookie", "type": "shop", "subtype": "bookmaker", "distanceM": 5.0},
        {"name": "Corner Cafe", "type": "amenity", "subtype": "cafe", "distanceM": 14.0},
    ]));
    assert_eq!(label.as_deref(), Some("Corner Cafe"));
    assert_eq!(source.as_deref(), Some("habit"));
    assert!(share.is_some_and(|p| p > 0.5 && p < 1.0), "{share:?}");
}

/// Never a guess: with nothing likelier than not it is the street's.
#[test]
fn a_stay_near_nothing_he_goes_to_is_in_its_street() {
    let (label, source, share) = asked(json!([
        {"name": "Bookie", "type": "shop", "subtype": "bookmaker", "distanceM": 25.0},
    ]));
    assert_eq!(label.as_deref(), Some("High Street"));
    assert_eq!(source.as_deref(), Some("residential"));
    assert_eq!(share, None);
}

#[test]
fn the_building_he_is_inside_wins_outright() {
    let (label, source, _) = asked(json!([
        {"name": "Corner Cafe", "type": "amenity", "subtype": "cafe", "distanceM": 5.0},
        {"name": "St Elsewhere", "type": "amenity", "subtype": "hospital", "distanceM": 90.0, "enclosing": true},
    ]));
    assert_eq!(label.as_deref(), Some("St Elsewhere"));
    assert_eq!(source.as_deref(), Some("enclosing"));
}
