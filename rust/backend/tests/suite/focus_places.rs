//! The weekly relearning's two halves and the list a day is read with, as the backend asks Lean
//! for them (`lean::focus_spots`, `focus_join`, `places_around`).
//!
//! Synthetic points: no tracked test carries real places. One `#[test]`: `lean::init()` starts
//! a runtime that parallel tests would race on.

use backend::lean::{FocusInput, Spot, Visit, focus_join, focus_spots, places_around};
use backend::learned_places::Stretches;
use health_api::v1::PlaceId;

const DAY: i64 = 86_400;
const METRE: f64 = 1.0 / 111_194.9;

/// A fix a minute for `minutes`, so many metres north of nowhere.
fn dwell(start_ts: i64, north_m: f64, minutes: i64) -> Vec<(i64, f64, f64, Option<f64>)> {
    (0..minutes)
        .map(|i| {
            let jitter = f64::from(i32::try_from(i % 5).unwrap_or(0));
            (
                start_ts + i * 60,
                (north_m + jitter) * METRE,
                0.0,
                Some(8.0),
            )
        })
        .collect()
}

#[test]
fn visits_are_learned_as_places_and_a_day_is_read_without_its_own() {
    backend::lean::init().expect("the Lean runtime must start");

    // Two shops 40 m apart, on four days each, and a street he stopped in once. In the first
    // shop he walked about, and the app read no stop.
    let noon = 1_000_000_000 / DAY * DAY + 12 * 3600;
    let mut points = Vec::new();
    let mut read = Stretches::default();
    let mut visit = |ts: i64, north_m: f64, walking: bool| {
        points.extend(dwell(ts, north_m, 30));
        let of = if walking {
            &mut read.walks
        } else {
            &mut read.stops
        };
        of.push((ts, ts + 30 * 60));
    };
    for d in 0..4 {
        visit(noon + d * DAY, 0.0, true);
        visit(noon + d * DAY + 3600, 40.0, false);
    }
    visit(noon + 9 * DAY, 5_000.0, false);

    let found = focus_spots(&FocusInput {
        points: &points,
        read: &read,
        kept: &[],
        sleep_windows: &[],
        habits_from: 0,
    })
    .expect("a well-formed history must not error");
    let sizes: Vec<usize> = found.spots.iter().map(|s| s.visits.len()).collect();
    assert_eq!(sizes, [4, 4, 1], "two shops and a street");
    assert!(found.spots.iter().all(|s| s.intent.is_none() && !s.private));
    // The raw fixes alone hold both shops of a day in one stay, or two: what teaches his
    // habits is theirs to say, but never nothing.
    assert!(!found.habit_stays.is_empty());

    // By two names they are two places, by one name one.
    let named = |a: &str, b: &str| {
        let names = [
            (found.spots[0].id, a.to_string()),
            (found.spots[1].id, b.to_string()),
        ];
        focus_join(&found.spots, &names, &[], &[], noon).expect("joined")
    };
    assert_eq!(named("Shop", "Cafe").places.len(), 3);
    let one = named("Hospital", "Hospital");
    assert_eq!(one.places.len(), 2);
    assert_eq!(one.places[0].visits.len(), 8);
    assert_eq!(one.places[0].spots, [found.spots[0].id, found.spots[1].id]);
    assert!(one.places.iter().all(|p| p.old_id.is_none()) && one.gone.is_empty());

    // The row at the same spot goes on, and the one at no spot is gone.
    let bits = backend::fold_payload::bits;
    let shop = &named("Shop", "Cafe").places[0];
    let old = [
        serde_json::json!([7, bits(shop.lat + 3.0 * METRE), bits(shop.lon), 1]),
        serde_json::json!([8, bits(1.0), bits(1.0), 1]),
    ];
    let again = focus_join(&found.spots, &[], &[], &old, noon).expect("joined");
    assert_eq!(again.places[0].old_id, Some(PlaceId(7)));
    assert_eq!(again.gone, [PlaceId(8)]);

    // The second day is read with the other days' visits, the street's own day without it.
    let visits: Vec<(PlaceId, Visit)> = found
        .spots
        .iter()
        .flat_map(|s: &Spot| s.visits.iter().map(|v| (PlaceId(s.id.0), *v)))
        .collect();
    let midnight = noon - 12 * 3600;
    let of = |d: i64| {
        let mut ps: Vec<(PlaceId, i64)> =
            places_around(&visits, midnight + d * DAY, midnight + (d + 1) * DAY, &[])
                .expect("a list")
                .iter()
                .map(|p| (p.id, p.visits))
                .collect();
        ps.sort_unstable();
        ps
    };
    let [a, b, street] = [0, 1, 2].map(|i| PlaceId(found.spots[i].id.0));
    assert_eq!(of(1), [(a, 3), (b, 3), (street, 1)]);
    assert_eq!(of(9), [(a, 4), (b, 4)]);
    // Half a year on, the shops are forgotten; a day of another year has only them all.
    assert_eq!(of(185), [(street, 1)]);
    assert_eq!(of(400), [(a, 4), (b, 4), (street, 1)]);

    // No history is a well-defined nothing: the job reaches this on a user with no points
    // yet, and an `Err` there would fail the whole weekly run.
    let none = focus_spots(&FocusInput {
        points: &[],
        read: &Stretches::default(),
        kept: &[],
        sleep_windows: &[],
        habits_from: 0,
    })
    .expect("an empty history is a normal answer, never an error");
    assert!(none.spots.is_empty() && none.habit_stays.is_empty());
    assert!(
        focus_join(&[], &[], &[], &[], 0)
            .expect("nothing")
            .places
            .is_empty()
    );
}
