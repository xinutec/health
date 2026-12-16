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

    // ── 5. `railmatch`: one ride, in time order, matched onto the line ───────
    let ride: Vec<(f64, f64, f64)> = (0..6)
        .map(|i| (f64::from(i) * 0.002, 0.00015, 1_000.0 + 30.0 * f64::from(i)))
        .collect();
    let backend::lean::RailMatch::Path(matched) =
        backend::lean::rail_match(&lines, &ride).expect("a well-formed ride is an answer")
    else {
        panic!("a ride along the line is matched");
    };
    assert!(matched.len() >= 2);
    assert!(
        matched
            .iter()
            .all(|p| p["lon"].as_f64().is_some_and(|lo| lo.abs() < 1e-6)),
        "every matched vertex lies on the line: {matched:?}"
    );
    // A tram line is not a train's track, and the refusal says so.
    let tram = vec![json!({ "name": "Test Line", "subtype": "tram", "coords": corridor() })];
    let refused = backend::lean::rail_match(&tram, &ride).expect("an answer");
    assert!(
        matches!(&refused, backend::lean::RailMatch::Refused(why) if why == "no train-carrying ways near the ride"),
        "a tram line is refused with its reason"
    );
}
