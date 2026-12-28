//! The day-input loaders' parsing decisions, off a database: what a loader does
//! with a blob it cannot read. The queries themselves are checked by
//! `backend check` against production.

use backend::classification_inputs::{
    js_num, next_date_string, overlaps, parse_hour_profile, parse_stops,
};
use serde_json::Value;

#[test]
fn an_absent_hour_profile_is_null_not_empty() {
    // null, not []. `hourProfileMatch` tests for null to mean "no
    // time-of-day signal"; an empty array is a profile asserting every hour is
    // equally unlikely.
    assert_eq!(parse_hour_profile(None), Value::Null);
    // An empty string is no profile.
    assert_eq!(parse_hour_profile(Some("")), Value::Null);
}

#[test]
fn a_real_hour_profile_is_comma_separated_per_mille_integers() {
    // The format: `round(f * 1000)` joined by commas. Read as JSON, every
    // profile would decode empty and still report success. A real stored value.
    let stored = "59,58,56,55,53,52,49,44,32,25,22,21,22,24,27,29,31,32,36,45,52,57,58,61";
    let got = parse_hour_profile(Some(stored));
    let arr = got.as_array().expect("a 24-bucket profile");
    assert_eq!(arr.len(), 24);
    assert_eq!(arr[0].as_f64(), Some(0.059));
    assert_eq!(arr[23].as_f64(), Some(0.061));
}

#[test]
fn a_profile_of_the_wrong_length_is_rejected_whole() {
    // 23 buckets is not a profile missing an hour: it is a value written by
    // something that is not `serializeHourProfile`. The length is checked
    // before any bucket is looked at.
    assert_eq!(parse_hour_profile(Some("1,2,3")), Value::Null);
    let twenty_five = (0..25).map(|_| "1").collect::<Vec<_>>().join(",");
    assert_eq!(parse_hour_profile(Some(&twenty_five)), Value::Null);
}

#[test]
fn a_non_numeric_bucket_voids_the_profile_rather_than_zeroing_it() {
    // A mined blob is evidence, so a corrupt one must read as "no evidence",
    // never as "this hour is impossible" — which is what a per-bucket default
    // of 0 would have claimed.
    let mut buckets = vec!["1"; 24];
    buckets[7] = "not-a-number";
    assert_eq!(parse_hour_profile(Some(&buckets.join(","))), Value::Null);
}

#[test]
fn an_empty_bucket_is_zero_because_that_is_what_number_does() {
    // An empty bucket reads as 0, as the profile's original reader did, not
    // as a void row; `str::parse` errors on "", so it is handled first.
    let mut buckets = vec!["1"; 24];
    buckets[3] = "";
    let got = parse_hour_profile(Some(&buckets.join(",")));
    let arr = got.as_array().expect("a 24-bucket profile");
    assert_eq!(arr[3].as_f64(), Some(0.0));
    assert_eq!(arr[2].as_f64(), Some(0.001));
}

// ---------------------------------------------------------------------------
// The mirror caches' drop rule (second tranche)
// ---------------------------------------------------------------------------

#[test]
fn a_route_with_fewer_than_two_stops_is_no_answer() {
    // The rule, not a size guard: the matcher anchors a leg's ends to stops, so
    // a one-stop route could never be selected.
    assert_eq!(parse_stops("[]"), None);
    assert_eq!(parse_stops(r#"[{"name":"only"}]"#), None);
    assert!(parse_stops(r#"[{"name":"a"},{"name":"b"}]"#).is_some());
}

#[test]
fn a_corrupt_stops_blob_drops_the_route_rather_than_the_day() {
    // Bus and rail-stop naming are additive evidence: the cost of a bad row is
    // an unnamed leg, and the cost of throwing is a timeline nobody can see.
    assert_eq!(parse_stops("{not json"), None);
    // An object is not a stop list. Without the array check this hands a map to
    // a consumer that walks it by index.
    assert_eq!(parse_stops(r#"{"a":1,"b":2}"#), None);
    assert_eq!(parse_stops("null"), None);
}

#[test]
fn the_stop_array_is_passed_through_verbatim() {
    // Order is the route's direction. The matcher reads it to tell an
    // outbound leg from an inbound one, so this must not be normalised,
    // sorted, or re-keyed on the way through.
    let raw = r#"[{"name":"first","lat":1.5},{"name":"second","lat":2.5},{"name":"third"}]"#;
    assert_eq!(parse_stops(raw), Some(serde_json::from_str(raw).unwrap()));
}

// ---------------------------------------------------------------------------
// The sleep windows' second date
// ---------------------------------------------------------------------------

#[test]
fn the_evening_night_is_filed_under_tomorrow() {
    // A sleep row is filed under the date it ends on, so the night starting
    // tonight is stored under tomorrow. Getting this wrong loses the evening
    // window silently — the day still renders, just without a night.
    assert_eq!(next_date_string("2026-06-16").unwrap(), "2026-06-17");
    // Month and year ends, because "+1 day" written as string arithmetic is
    // where this would break and it would break on 12 days a year.
    assert_eq!(next_date_string("2026-06-30").unwrap(), "2026-07-01");
    assert_eq!(next_date_string("2026-12-31").unwrap(), "2027-01-01");
    // A leap year, since 2026 is not one and a test written only against it
    // would pass on a February that does not exist.
    assert_eq!(next_date_string("2024-02-28").unwrap(), "2024-02-29");
    assert_eq!(next_date_string("2026-02-28").unwrap(), "2026-03-01");
}

#[test]
fn a_date_that_is_not_a_date_is_an_error_not_a_guess() {
    // The date reaches this from a request path. Defaulting it would query a
    // day nobody asked about and return that day's sleep as this day's.
    assert!(next_date_string("not-a-date").is_err());
    assert!(next_date_string("2026-13-01").is_err());
    assert!(next_date_string("").is_err());
}

// ---------------------------------------------------------------------------
// JS number rendering
// ---------------------------------------------------------------------------

#[test]
fn an_integral_double_renders_without_a_fraction() {
    // The byte string: the client renders `25`, serde_json `25.0`.
    assert_eq!(js_num(25.0).to_string(), "25");
    assert_eq!(js_num(0.0).to_string(), "0");
    assert_eq!(js_num(998.0).to_string(), "998");
    assert_eq!(js_num(-3.0).to_string(), "-3");
    // Invisible to A `jq` diff, which is how this survived the first parity
    // pass: jq parses both sides to doubles, so 25.0 == 25 and a keyed
    // comparison reports no mismatch. Only the serialised text shows it.
    assert_ne!(serde_json::json!(25.0_f64).to_string(), "25");
}

#[test]
fn a_fractional_double_keeps_its_fraction() {
    // A cast to i64 would have changed the value rather than the rendering, and
    // `radius_m` is fractional for most places.
    assert_eq!(js_num(25.5).to_string(), "25.5");
    assert_eq!(js_num(0.059).to_string(), "0.059");
    assert_eq!(js_num(-0.178999).to_string(), "-0.178999");
}

#[test]
fn a_value_outside_i64_is_left_alone_rather_than_saturated() {
    // `as i64` saturates, so an out-of-range integral double would otherwise
    // become i64::MAX — a wrong number that looks like a right one.
    assert!(js_num(f64::NAN).is_null() || js_num(f64::NAN) == "null");
    // serde and JavaScript agree on the exponent form here: both write `1e+30`.
    assert_eq!(js_num(1e30).to_string(), "1e+30");
}

#[test]
fn a_sleep_stage_over_midnight_belongs_to_both_days() {
    let day = (86_400, 172_800);
    let stage = (84_600, 87_600);
    assert!(overlaps(stage, day));
    assert!(overlaps(stage, (0, 86_400)));
    // One that ends as the day begins is the day before's, one that begins as it
    // ends the next one's.
    assert!(!overlaps((84_600, 86_400), day));
    assert!(!overlaps((172_800, 174_000), day));
}
