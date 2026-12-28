//! `lean::rail_snap` and `lean::rail_match`, the `railsnap` and `railmatch`
//! modes, as `rail_route.rs` calls them.
//!
//! The corridor is synthetic: no tracked test carries real places, and a
//! straight corridor makes the refusals unambiguous. One `#[test]`, since
//! `lean::init()` starts a runtime that parallel tests would race on.

use backend::fold_payload::bits;
use serde_json::json;

/// A point on the wire: `[latBits, lonBits]`, as `parseSnapPt` reads it.
fn pt(lat: f64, lon: f64) -> serde_json::Value {
    json!([bits(lat), bits(lon)])
}

/// A synthetic corridor: 11 collinear points running north from the origin.
fn corridor() -> Vec<serde_json::Value> {
    (0..11).map(|i| pt(f64::from(i) * 0.001, 0.0)).collect()
}

/// Stations at the two ends of that corridor, named so nothing reads as a real
/// place.
fn stations() -> Vec<serde_json::Value> {
    vec![
        json!({ "name": "Alpha Halt", "subtype": "station",
                "latBits": bits(0.0), "lonBits": bits(0.0) }),
        json!({ "name": "Beta Halt", "subtype": "station",
                "latBits": bits(0.010), "lonBits": bits(0.0) }),
    ]
}

/// `n` fixes strung along the corridor, offset by ~1 m so they are a cloud
/// around the line rather than the line itself.
fn cloud(n: usize) -> Vec<(f64, f64)> {
    (0..n)
        .map(|i| {
            let t = i as f64 / (n.max(2) - 1) as f64;
            (t * 0.010, 0.00001)
        })
        .collect()
}

#[test]
fn rail_snap_routes_a_leg_and_refuses_the_two_ways_it_should() {
    backend::lean::init().expect("the Lean runtime must start");

    let lines = vec![json!({
        "name": "Test Line", "subtype": "rail", "coords": corridor()
    })];

    // ── 1. The corridor form routes a leg ────────────────────────────────────
    // 12 fixes is exactly `minCloudFixes`, so this is the first cloud thick
    // enough to evidence a corridor.
    let path = backend::lean::rail_snap(
        "Alpha Halt → Beta Halt",
        1_000.0,
        2_000.0,
        &lines,
        &stations(),
        &cloud(12),
        false,
    )
    .expect("a well-formed request must not error");

    let path = path.expect("12 fixes along a named corridor must route");
    assert!(
        path.len() >= 2,
        "a route between two stations is at least two points, got {path:?}"
    );
    // It routed along the corridor, not off it: every returned point sits on
    // the meridian the corridor was built on.
    for p in &path {
        let lon = p["lon"].as_f64().expect("each point carries a lon");
        assert!(
            lon.abs() < 1e-6,
            "the corridor is at lon 0; the route left it at {lon}"
        );
    }

    // ── 2. A thin cloud refuses, and a refusal is not an error ───────────────
    // Under `minCloudFixes` (12) there is no corridor evidence: `Ok(None)`, not
    // the `Err` a malformed request gets.
    let thin = backend::lean::rail_snap(
        "Alpha Halt → Beta Halt",
        1_000.0,
        2_000.0,
        &lines,
        &stations(),
        &cloud(11),
        false,
    )
    .expect("a thin cloud is a refusal, never an error");
    assert!(thin.is_none(), "11 fixes is below the floor, got {thin:?}");

    // ── 3. The two entry points are not interchangeable ──────────────────────
    // `snapTrainSegmentOnLine` uses the line name, not a cloud, so it answers
    // with zero fixes; without a ` · Line` suffix it refuses.
    let on_line = backend::lean::rail_snap(
        "Alpha Halt → Beta Halt · Test Line",
        1_000.0,
        2_000.0,
        &lines,
        &stations(),
        &[],
        true,
    )
    .expect("the on-line form must answer");
    assert!(
        on_line.is_some(),
        "the line name is the disambiguator; an empty cloud is not a refusal here"
    );

    let unnamed_line = backend::lean::rail_snap(
        "Alpha Halt → Beta Halt",
        1_000.0,
        2_000.0,
        &lines,
        &stations(),
        &[],
        true,
    )
    .expect("a missing line name is a refusal, never an error");
    assert!(
        unnamed_line.is_none(),
        "with no ` · Line` the on-line form has nothing to route over"
    );

    // ── 4. A leg that begins and ends at one station is not a journey ────────
    let same = backend::lean::rail_snap(
        "Alpha Halt → Alpha Halt",
        1_000.0,
        2_000.0,
        &lines,
        &stations(),
        &cloud(12),
        false,
    )
    .expect("board == alight is a refusal, never an error");
    assert!(same.is_none(), "board and alight are the same station");

    // ── 5. `railmatch`: a route's rides, each in time order, matched on the line
    // The fixes begin 330 m on from the one station and end 330 m before the
    // other, as in a tunnel; the track does not.
    let ride: Vec<backend::head::Fix> = (0..6)
        .map(|i| backend::head::Fix {
            ts: 1_000 + 30 * i64::from(i),
            lat: 0.003 + f64::from(i) * 0.0008,
            lon: 0.00015,
            accuracy: None,
        })
        .collect();
    let short = ride[..2].to_vec();
    let rides = [short, ride];
    let key = "Alpha Halt → Beta Halt";
    let on_line = backend::lean::rail_match(key, &lines, &stations(), &rides).expect("an answer");
    let (which, path) = on_line.matched.expect("a ride along the line is matched");
    assert_eq!(which, 1, "the fullest ride comes first");
    assert!(on_line.refused.is_empty());
    let end = |p: Option<&serde_json::Value>| p.and_then(|p| p["lat"].as_f64()).expect("a point");
    assert_eq!((end(path.first()), end(path.last())), (0.0, 0.010));
    assert!(
        path.iter()
            .all(|p| p["lon"].as_f64().is_some_and(|lo| lo.abs() < 1e-6)),
        "every matched vertex lies on the line: {path:?}"
    );
    // A tram line is not a train's track, and each ride's refusal says so.
    let tram = vec![json!({ "name": "Test Line", "subtype": "tram", "coords": corridor() })];
    let on_tram = backend::lean::rail_match(key, &tram, &stations(), &rides).expect("an answer");
    assert!(on_tram.matched.is_none());
    assert_eq!(
        on_tram.refused,
        [
            "6 fixes: no train-carrying ways near the ride",
            "2 fixes: no train-carrying ways near the ride"
        ]
    );
    // The decoder's placeholder is many journeys: no one ride's track is kept
    // under it.
    let unnamed =
        backend::lean::rail_match("unknown_rail", &lines, &stations(), &rides).expect("an answer");
    assert!(unnamed.matched.is_none());
    assert_eq!(unnamed.refused, ["the label names no journey"]);
}
