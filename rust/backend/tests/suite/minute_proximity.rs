//! Per-minute rail/road proximity across the FFI: the seam, not the arithmetic
//! (pinned in `Verified/Hsmm/RailRoadProximity.lean`). The two modes and
//! `assemblesegments` must agree on encoding and field order.

use backend::fold_payload::bits;
use backend::lean::{self, ProximityAnswer};

fn setup() {
    lean::init().expect("the Lean runtime must start");
}

const T0: i64 = 1_000_000;
const T1: i64 = T0 + 1440 * 60;

fn way(kind: &str, subtype: &str, d: f64) -> serde_json::Value {
    serde_json::json!({ "type": kind, "subtype": subtype, "name": null, "distanceM": bits(d) })
}

/// One query per ~11 m, not one per fix. This is the whole cost argument: a
/// stationary day is hundreds of minutes at one place, and without the collapse
/// each of them would be its own five-query OSM fan-out.
#[test]
fn a_stationary_hour_costs_one_osm_query() {
    setup();
    let pts: Vec<(i64, f64, f64)> = (0..60)
        .map(|m| (T0 + m * 60 + 5, 51.512_300 + (m as f64) * 1e-7, -0.1))
        .collect();
    let plan = lean::proximity_queries(T0, T1, &pts).unwrap();
    assert_eq!(
        plan.minutes.as_array().unwrap().len(),
        60,
        "every minute with a fix is still a minute"
    );
    assert_eq!(plan.queries.len(), 1, "but they share one location");
}

/// A fix outside the local day is dropped, not clamped. Clamped, yesterday's
/// 23:59 fix becomes this day's minute 0 and gives the day a starting location it
/// never had.
#[test]
fn fixes_outside_the_day_produce_no_minutes() {
    setup();
    let plan = lean::proximity_queries(T0, T1, &[(T0 - 1, 51.5, -0.1), (T1, 51.5, -0.1)]).unwrap();
    assert!(plan.minutes.as_array().unwrap().is_empty());
    assert!(plan.queries.is_empty());
}

/// The row is `[ts, road, rail, roadMax]` and the struct names rail first;
/// swapped, every fix is on a road, the evidence against a tube line.
#[test]
fn the_table_is_ts_then_road_then_rail() {
    setup();
    let plan = lean::proximity_queries(T0, T1, &[(T0 + 5, 51.5, -0.1)]).unwrap();
    let q = &plan.queries[0];
    let answers = vec![ProximityAnswer::new(
        q,
        vec![
            way("highway", "primary", 30.0),
            way("railway", "rail", 12.0),
        ],
    )];
    let (table, unanswered) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    assert_eq!(unanswered, 0);
    assert_eq!(
        table,
        serde_json::json!([[T0, bits(30.0), bits(12.0), null]]),
        "road is element 1 and rail element 2; an untagged road has no limit"
    );
}

/// The limit is the nearest drivable road's, in km/h, read from the tags the
/// way carries: a farther motorway's would make a side street a fast road.
#[test]
fn the_row_carries_the_nearest_roads_limit() {
    setup();
    let plan = lean::proximity_queries(T0, T1, &[(T0 + 5, 51.5, -0.1)]).unwrap();
    let tagged = |subtype: &str, d: f64, maxspeed: &str| {
        let mut w = way("highway", subtype, d);
        w["maxspeed"] = serde_json::json!(maxspeed);
        w
    };
    let answers = vec![ProximityAnswer::new(
        &plan.queries[0],
        vec![
            tagged("motorway", 40.0, "120"),
            tagged("residential", 6.0, "30 mph"),
        ],
    )];
    let (table, _) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    assert_eq!(
        table,
        serde_json::json!([[T0, bits(6.0), null, bits(30.0 * 1.609_344)]])
    );
}

/// Dutch motorways allow 130 from seven in the evening: seven there, an hour before
/// it is at home.
#[test]
fn a_limit_that_turns_on_the_hour_reads_the_clock_there() {
    setup();
    // 16:59 and 17:01 UTC on a day in May, somewhere in the Netherlands.
    let t0 = 1_778_173_140;
    let there = (52.0, 5.5);
    let pts = [(t0, there.0, there.1), (t0 + 120, there.0, there.1)];
    let plan = lean::proximity_queries(t0, t0 + 3600, &pts).unwrap();
    let mut a15 = way("highway", "motorway", 6.0);
    a15["maxspeed"] = serde_json::json!("100");
    a15["maxspeedConditional"] = serde_json::json!("130 @ (19:00-06:00)");
    let answers = vec![ProximityAnswer::new(&plan.queries[0], vec![a15])];
    let (table, _) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    let limits: Vec<_> = table
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r[3].clone())
        .collect();
    assert_eq!(limits, [bits(100.0), bits(130.0)]);
}

/// A declined query is counted, not sent as an empty way list, which would
/// claim no railway within 300 m.
#[test]
fn a_declined_query_leaves_no_row_and_is_counted() {
    setup();
    let plan =
        lean::proximity_queries(T0, T1, &[(T0 + 5, 51.5, -0.1), (T0 + 65, 52.9, -0.1)]).unwrap();
    assert_eq!(plan.queries.len(), 2);
    // Only the first query is answered — the second is what a decline looks like.
    let answers = vec![ProximityAnswer::new(
        &plan.queries[0],
        vec![way("railway", "rail", 12.0)],
    )];
    let (table, unanswered) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    assert_eq!(table, serde_json::json!([[T0, null, bits(12.0), null]]));
    assert_eq!(unanswered, 1);
}

/// An answered query with nothing in range is not a decline: no row either way,
/// but `unanswered` is what tells the two apart in a log line.
#[test]
fn an_empty_neighbourhood_is_answered() {
    setup();
    let plan = lean::proximity_queries(T0, T1, &[(T0 + 5, 51.5, -0.1)]).unwrap();
    let answers = vec![ProximityAnswer::new(&plan.queries[0], vec![])];
    let (table, unanswered) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    assert_eq!(table, serde_json::json!([]));
    assert_eq!(unanswered, 0, "asked and answered, just empty");
}

/// The two modes and the decoder agree on the bit-pattern encoding: the real
/// table run into the real decoder.
#[test]
fn the_table_feeds_assemblesegments_unread() {
    setup();
    let pts: Vec<(i64, f64, f64)> = (0..3)
        .map(|m| (T0 + m * 60 + 30, 51.5 + (m as f64) * 0.001, -0.1))
        .collect();
    let plan = lean::proximity_queries(T0, T1, &pts).unwrap();
    let answers: Vec<_> = plan
        .queries
        .iter()
        .map(|q| ProximityAnswer::new(q, vec![way("railway", "subway", 1e-7)]))
        .collect();
    let (table, _) = lean::proximity_table(&plan.minutes, &answers).unwrap();
    // 1e-7 is the reason for the bit patterns: it is exactly the value that a
    // decimal round trip is not obliged to preserve.
    assert!(
        table.to_string().contains(&bits(1e-7)),
        "the table must carry the bit pattern, got {table}"
    );

    let segs = lean::assemble_segments(&crate::with_record(serde_json::json!({
        "observation": {
            "startUtc": T0,
            "points": pts.iter().map(|(ts, lat, lon)| serde_json::json!({
                "ts": ts, "lat": lat, "lon": lon, "speedKmh": 0.0
            })).collect::<Vec<_>>(),
            "hr": [], "steps": [], "sleep": [],
            "localCtx": (0..1440).map(|m| [(m / 60) % 24, 1]).collect::<Vec<_>>(),
            "proximity": table,
        },
        "edges": [], "places": [], "nodes": null, "continuity": null,
        "flags": {},
        "maxD": 30,
    })))
    .expect("the decoder must accept the table this pipeline produces")
    .expect("a viable path");
    assert!(!segs.as_array().unwrap().is_empty());
}

/// `gpsoutliers` is reached only through the decode path. The Lean guards
/// cover the filter; this covers that the wire round trip reaches it at all, and
/// that a fix survives it bit-exact rather than through a decimal rendering.
#[test]
fn the_outlier_filter_is_reachable_and_exact() {
    use backend::lean::GpsFix;
    let fix = |ts: i64, lat: f64, lon: f64| GpsFix {
        ts,
        lat,
        lon,
        speed_kmh: 0.0,
        accuracy_m: None,
    };
    setup();
    // Six clustered fixes and one 55 km teleport, the shape of the Lean guard.
    let day = vec![
        fix(0, 51.5, -0.1),
        fix(60, 51.501, -0.101),
        fix(120, 51.499_5, -0.099_8),
        fix(180, 52.0, -0.5),
        fix(240, 51.500_5, -0.100_2),
        fix(300, 51.500_100_000_000_01, -0.099_9),
        fix(360, 51.499_8, -0.100_1),
    ];
    let kept = backend::lean::drop_gps_outliers(&day).unwrap();
    assert_eq!(
        kept.iter().map(|p| p.ts).collect::<Vec<_>>(),
        vec![0, 60, 120, 240, 300, 360],
        "the teleport at 180 must be the only fix dropped"
    );
    // The last digit matters. The filter is a passthrough for what it keeps,
    // so a coordinate that changed here would be a transport defect and would
    // shift every downstream median by an invisible amount.
    assert_eq!(kept[4].lat, 51.500_100_000_000_01);
}

/// An empty day is an empty answer, not a failure. A day with no fixes still
/// has to decode; if this threw, every gap in the phone's history would become a
/// failed cron run.
#[test]
fn a_day_with_no_fixes_asks_nothing() {
    setup();
    assert!(backend::lean::drop_gps_outliers(&[]).unwrap().is_empty());
    let plan = lean::proximity_queries(T0, T1, &[]).unwrap();
    assert!(plan.queries.is_empty());
    let (table, unanswered) = lean::proximity_table(&plan.minutes, &[]).unwrap();
    assert_eq!(table, serde_json::json!([]));
    assert_eq!(unanswered, 0);
}
