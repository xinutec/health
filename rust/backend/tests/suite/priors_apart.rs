//! His habits for a day through the real Lean op (`lean::priors_apart` →
//! `Verified.Geo.VenuePrior.priorsApart`), not a Rust model of it.

use backend::lean::{self, WirePriorEvent, priors_apart};

const DAY_S: i64 = 86_400;

/// Per test, not once: nextest runs each in its own process, so a
/// `OnceLock` guard in one says nothing about another.
fn boot() {
    lean::init().expect("the Lean runtime must start");
}

fn ev(subtype: &str, start_unix: i64, weight: f64) -> WirePriorEvent {
    WirePriorEvent {
        subtype: subtype.into(),
        start_unix,
        dwell: 1,
        hour: 10,
        weight_bits: weight.to_bits().to_string(),
    }
}

fn kinds(v: &serde_json::Value) -> Vec<String> {
    let mut kinds: Vec<String> = v["bySubtype"]
        .as_object()
        .expect("bySubtype is an object")
        .keys()
        .cloned()
        .collect();
    kinds.sort();
    kinds
}

/// The days before and after teach him alike; the day's own visit, learned from the
/// fixes it would explain, does not, nor does one from another year.
#[test]
fn a_day_is_judged_by_the_days_around_it() {
    boot();
    let visits = [
        ev("cafe", 9 * DAY_S, 1.0),
        ev("cinema", 10 * DAY_S, 1.0),
        ev("cinema", 11 * DAY_S - 1, 1.0),
        ev("restaurant", 11 * DAY_S, 1.0),
        ev("zoo", 400 * DAY_S, 1.0),
    ];
    let v = priors_apart(&visits, 10 * DAY_S, 11 * DAY_S).unwrap();
    assert_eq!(v["totalVisits"], 2.0);
    assert_eq!(kinds(&v), ["cafe", "restaurant"]);
}

/// No visit is no habit, not an error.
#[test]
fn without_a_visit_there_is_no_habit() {
    boot();
    let v = priors_apart(&[], 0, DAY_S).unwrap();
    assert_eq!(v["totalVisits"], 0.0);
    assert!(kinds(&v).is_empty());
}

/// A visit is shared out among the venues near it, so its parts cross as bits.
#[test]
fn a_part_of_a_visit_crosses_intact() {
    boot();
    let v = priors_apart(&[ev("cafe", 0, 0.478)], DAY_S, 2 * DAY_S).unwrap();
    assert_eq!(v["totalVisits"], 0.478);
}
