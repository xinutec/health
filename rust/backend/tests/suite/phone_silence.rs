//! What the message about a silent phone says.

use backend::phone_silence::message;

/// A summer's day, 14:05 UTC.
const T: i64 = 1_782_914_700;
const H: i64 = 3600;

fn title(since: i64, now: i64, zone: Option<&str>) -> String {
    message(since, now, zone, false, "https://health.example/")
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
