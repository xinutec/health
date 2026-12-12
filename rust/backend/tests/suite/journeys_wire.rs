//! `Verified.Journeys` over the worker wire: days as `decoded_days` stores
//! them in, minutes out. The rules are pinned in Lean; this pins the shapes.

use health_api::v1::PlaceId;
use serde_json::json;

fn seg(mode: &str, line: Option<&str>, place: Option<i64>, a: i64, b: i64) -> serde_json::Value {
    json!({ "mode": mode, "lineName": line, "placeId": place, "startTs": a, "endTs": b })
}

/// Home (1) until 0; a 12-minute walk, 2 on the platform, a 25-minute ride, a
/// 6-minute walk to work (2).
fn day(shift: i64, line: &str) -> serde_json::Value {
    json!([
        seg("stationary", None, Some(1), shift - 600, shift),
        seg("walking", None, None, shift, shift + 720),
        seg("stationary", None, None, shift + 720, shift + 840),
        seg("train", Some(line), None, shift + 840, shift + 2340),
        seg("walking", None, None, shift + 2340, shift + 2700),
        seg("stationary", None, Some(2), shift + 2700, shift + 9000),
    ])
}

#[test]
fn days_in_minutes_out() {
    let days = [
        day(0, "Metropolitan Line"),
        day(86_400, "Metropolitan Line"),
        day(172_800, "Jubilee Line"),
    ];
    let s = backend::lean::journeys(PlaceId(1), PlaceId(2), &days).unwrap();
    assert_eq!(s.n, 3);
    let access = s.access.unwrap();
    assert_eq!((access.n, access.median_min), (3, 14.0));
    assert_eq!(s.walking.unwrap().median_min, 12.0);
    let lines: Vec<(&str, u32)> = s
        .by_first_line
        .iter()
        .map(|l| (l.line.as_str(), l.door_to_door.n))
        .collect();
    assert_eq!(lines, [("Metropolitan Line", 2), ("Jubilee Line", 1)]);
    assert_eq!(s.by_first_line[0].door_to_door.median_min, 45.0);
}

#[test]
fn no_journeys_is_an_empty_summary_not_an_error() {
    let s =
        backend::lean::journeys(PlaceId(2), PlaceId(1), &[day(0, "Metropolitan Line")]).unwrap();
    assert_eq!(s.n, 0);
    assert!(s.access.is_none() && s.by_first_line.is_empty());
}

#[test]
fn the_window_is_lean_s() {
    assert_eq!(backend::lean::journeys_window(None).unwrap(), 180);
    assert_eq!(backend::lean::journeys_window(Some(10_000)).unwrap(), 400);
}

#[test]
fn now_is_the_segment_holding_the_newest_fix_and_nothing_after() {
    // On the train at +1000; the stored day goes on to "at work" after it.
    let d = day(0, "Metropolitan Line");
    let s = backend::lean::journeys_now(&d, 1000)
        .unwrap()
        .expect("a segment");
    assert_eq!(
        (s.mode.as_str(), s.line.as_deref()),
        ("train", Some("Metropolitan Line"))
    );
    assert_eq!((s.start, s.stop), (840, 1000));
    // Before the day's first segment: nothing to say.
    assert!(backend::lean::journeys_now(&d, -1000).unwrap().is_none());
}
