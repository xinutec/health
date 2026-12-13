//! The Overpass client's response handling. Overpass omits `elements` for an
//! empty result; read as an error, a genuinely empty tile would count against
//! the region and block a mirror rebuild.

use backend::overpass::elements;

#[test]
fn missing_elements_is_empty_not_an_error() {
    assert!(elements(r#"{"version":0.6}"#).unwrap().is_empty());
    assert!(elements(r#"{"elements":null}"#).unwrap().is_empty());
    assert!(elements(r#"{"elements":[]}"#).unwrap().is_empty());
}

#[test]
fn elements_are_returned_in_order() {
    // Member order is the route direction downstream, so the transport layer
    // must not reorder.
    let e = elements(r#"{"elements":[{"id":1},{"id":2},{"id":3}]}"#).unwrap();
    assert_eq!(e.len(), 3);
    assert_eq!(e[0]["id"], 1);
    assert_eq!(e[2]["id"], 3);
}

#[test]
fn a_non_array_elements_is_an_error_not_an_empty_mirror() {
    // Refuse rather than default. An unreadable response that decoded to "no
    // elements" would look exactly like an empty region and silently shrink the
    // cache — the same class of defect as the DECIMAL columns reading as 0.0.
    assert!(elements(r#"{"elements":{"id":1}}"#).is_err());
    assert!(elements(r#"{"elements":42}"#).is_err());
    assert!(elements("not json").is_err());
    assert!(elements("").is_err());
}

// --- which server is asked ----------------------------------------------

use backend::overpass::server_from;

#[test]
fn only_our_own_server_is_asked() {
    assert_eq!(server_from(None), None);
    assert_eq!(server_from(Some("  ")), None);
    for public in [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ] {
        assert_eq!(server_from(Some(public)), None, "{public}");
    }
    let ours = "http://overpass.health.svc:80/api/interpreter";
    assert_eq!(server_from(Some(ours)).as_deref(), Some(ours));
}

// --- a ban must not be retried ------------------------------------

use backend::overpass::Outcome;

// `Outcome::may_retry` is the production predicate, called here rather than
// restated. Written out again as a local `matches!`, these tests would pass
// whatever the tile loop actually does — including the opposite of this.

#[test]
fn a_throttled_tile_may_be_retried() {
    // 504 and 429 are the server talking. It has not stopped taking our
    // packets: a run can lose 15 tiles to 504s while other tiles in the same
    // window answer normally.
    let throttled = Outcome::AllFailed {
        errors: vec!["https://overpass-api.de/api/interpreter returned 504".into()],
        answered: true,
    };
    assert!(throttled.may_retry());
}

#[test]
fn a_banned_tile_is_not_retried() {
    // During a ban every connection is refused at once, `/api/status` included,
    // so `wait_for_slot` returns 0 and an unpaced retry would double the load.
    let banned = Outcome::AllFailed {
        errors: vec!["https://overpass-api.de/api/interpreter: error sending request".into()],
        answered: false,
    };
    assert!(!banned.may_retry());
}

#[test]
fn a_success_or_a_permanent_refusal_is_not_retried() {
    assert!(!Outcome::Ok("{}".into()).may_retry());
    assert!(!Outcome::Permanent { status: 400 }.may_retry());
}

// --- a 200 that is no answer ------------------------------------------------

use backend::overpass::refusal;

/// What `kumi.systems` sent, with a 200, while its database was down.
const DEAD_DATABASE_PAGE: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en" lang="en">
<head><title>OSM3S Response</title></head>
<body>
<p>The data included in this document is from www.openstreetmap.org. The data is made available under ODbL.</p>
<p><strong style="color:#FF0000">Error</strong>: runtime error: open64: 2 No such file or directory /opt/osm/db//osm3s_osm_base Unix_Socket::7 </p>
</body>
</html>"#;

#[test]
fn an_error_page_is_a_refusal_carrying_what_the_mirror_said() {
    // Taken as an answer, it failed to parse outside the mirror loop: the other
    // mirror was never asked, and the drain died with the key's outcome unwritten.
    let why = refusal(DEAD_DATABASE_PAGE).expect("an HTML page is not an answer");
    assert!(why.starts_with("runtime error: open64"), "{why}");
    assert!(why.len() <= 200);
    assert!(refusal("").is_some());
    assert!(refusal("<html></html>").is_some());
}

#[test]
fn a_json_answer_is_not_a_refusal() {
    assert_eq!(refusal(r#"{"elements":[]}"#), None);
    assert_eq!(refusal("\n  {\"version\":0.6}"), None);
}

#[test]
fn a_query_overpass_gave_up_on_is_an_error_not_an_empty_area() {
    // A timeout arrives as a 200 with no elements and a `remark`. Read as an
    // answer, it records the area as fetched and empty.
    let timed_out = r#"{"elements":[],"remark":"runtime error: Query timed out in \"query\" at line 1 after 26 seconds."}"#;
    let err = elements(timed_out).unwrap_err();
    assert!(format!("{err:#}").contains("Query timed out"), "{err:#}");
    // A feature tagged `remark` is data.
    assert_eq!(
        elements(r#"{"elements":[{"id":1,"tags":{"remark":"runtime error"}}]}"#)
            .unwrap()
            .len(),
        1
    );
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
    let answer = serde_json::json!({ "version": 0.6, "elements": [
        { "type": "node", "id": 1, "lat": 51.505, "lon": -0.125, "tags": { "error": "x" } } ]})
    .to_string();
    assert_eq!(backend::overpass::refusal(&answer), None);
    assert_eq!(
        backend::overpass::elements(&answer).expect("reads").len(),
        1
    );
}
