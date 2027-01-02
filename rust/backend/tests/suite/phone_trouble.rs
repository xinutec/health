//! What the messages about the phone say.

use backend::phone_trouble::{no_gps_message, silence_message};

/// A summer's day, 14:05 UTC.
const T: i64 = 1_782_914_700;
const H: i64 = 3600;
const PAGE: &str = "https://health.example/";

fn title(since: i64, now: i64, zone: Option<&str>) -> String {
    silence_message(since, now, zone, false, PAGE)
        .expect("a message")
        .title
}

#[test]
fn the_clock_is_the_one_where_the_phone_was() {
    let said = |zone| title(T, T + 2 * H, zone);
    assert_eq!(said(Some("Europe/London")), "No position since 15:05");
    assert_eq!(said(Some("Europe/Paris")), "No position since 16:05");
    assert_eq!(said(None), "No position since 14:05 UTC");
}

/// The day is named where it is not today's, and today is the phone's own.
#[test]
fn a_silence_since_yesterday_names_the_day() {
    let evening = T + 9 * H; // 00:05 in London, 23:05 UTC
    assert_eq!(
        title(evening - H, evening + H, Some("Europe/London")),
        "No position since 1 Jul, 23:05"
    );
    assert_eq!(
        title(evening - H, evening, None),
        "No position since 22:05 UTC"
    );
}

/// Its title says what was seen on the walks, and keeps to it: a cause is not known.
#[test]
fn a_dead_gps_is_told_by_the_walks() {
    let m = no_gps_message(4, true, PAGE);
    assert_eq!(m.title, "No GPS on your last 4 walks");
    assert!(
        m.text.contains("Restarting the phone may help"),
        "{}",
        m.text
    );
    assert!(m.quiet, "at night without a sound");
    assert_eq!(m.click, PAGE);
}
