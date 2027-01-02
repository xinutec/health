//! A phone whose GPS is dead goes on sending positions, by Wi-Fi and cell: which walks say so,
//! and what ntfy is asked.

use backend::freshness::gps_reason;
use backend::lean::LastSpeed;
use backend::ntfy::Ntfy;
use backend::phone_trouble::{last_speed, tell};
use serde_json::{Value, json};
use sqlx::MySqlPool;

use crate::stand_in::{Asked, PAGE, clean, posted, stand_in, taken_back};

/// A summer's day, 08:00 UTC.
const T: i64 = 1_782_892_800;
const MIN: i64 = 60;

/// A fix each minute of a walk, with a speed or without. `from` is minutes after [`T`].
async fn walked(pool: &MySqlPool, from: i64, minutes: i64, speed: Option<i16>) -> Value {
    for m in from..from + minutes {
        sqlx::query(
            "INSERT INTO motion_log (user_id, ts, lat, lon, vel) VALUES ('tester', ?, 51.5, -0.1, ?)",
        )
        .bind(T + m * MIN)
        .bind(speed)
        .execute(pool)
        .await
        .expect("a fix");
    }
    stretch("walking", from, minutes)
}

fn stretch(mode: &str, from: i64, minutes: i64) -> Value {
    json!({"mode": mode, "startTs": T + from * MIN, "endTs": T + (from + minutes) * MIN})
}

/// The day as the decoder stored it.
async fn day(pool: &MySqlPool, segments: &[Value]) {
    sqlx::query(
        "REPLACE INTO decoded_days (user_id, date, classifier_version, segments_json) \
         VALUES ('tester', DATE(FROM_UNIXTIME(?)), 1, ?)",
    )
    .bind(T)
    .bind(Value::from(segments).to_string())
    .execute(pool)
    .await
    .expect("the day");
}

/// Three walks in a row without any speed are a dead GPS; a stay, a walk too short and one
/// with hardly a fix say nothing, and the first speed again ends it.
#[tokio::test]
async fn three_walks_without_a_speed_are_a_dead_gps() {
    let (pool, _turn) = crate::database().await;
    clean(&pool).await;
    let seen = async || last_speed(&pool, "tester").await.expect("ask");
    let dead = async || gps_reason(seen().await).expect("judge").is_some();
    let walks = |ts, walks| {
        Some(LastSpeed {
            ts: T + ts * MIN,
            walks,
        })
    };
    assert_eq!(seen().await, None, "a phone that never sent a speed");

    let mut segments = vec![
        walked(&pool, 0, 10, Some(5)).await,
        stretch("stationary", 10, 50),
        walked(&pool, 60, 4, None).await,
        walked(&pool, 70, 10, None).await,
        stretch("walking", 85, 10),
        walked(&pool, 100, 10, None).await,
    ];
    day(&pool, &segments).await;
    assert_eq!(seen().await, walks(9, 2));
    assert!(!dead().await);

    segments.push(walked(&pool, 120, 10, None).await);
    day(&pool, &segments).await;
    assert_eq!(seen().await, walks(9, 3));
    assert!(dead().await);

    segments.push(walked(&pool, 140, 10, Some(4)).await);
    day(&pool, &segments).await;
    assert_eq!(seen().await, walks(149, 0));
    assert!(!dead().await);
}

fn no_gps(walks: u32) -> Asked {
    posted(
        "phone-gps",
        &format!("No GPS on your last {walks} walks"),
        "Your positions come from Wi-Fi and cell only. Restarting the phone may help.",
    )
}

/// One message at the third walk, however many follow and however the day is read again; gone
/// with the first speed, before its walk is read.
#[tokio::test]
async fn a_dead_gps_is_told_once_and_taken_back_on_a_speed() {
    let (pool, _turn) = crate::database().await;
    clean(&pool).await;
    let (s, cfg) = stand_in().await;
    let http = backend::http::client().expect("client");
    let ntfy = Ntfy {
        http: &http,
        cfg: &cfg,
    };
    let look = async |minute: i64| {
        tell(&pool, &ntfy, PAGE, T + minute * MIN)
            .await
            .expect("tell");
        s.asked()
    };

    let mut segments = vec![
        walked(&pool, 0, 10, Some(5)).await,
        walked(&pool, 20, 10, None).await,
        walked(&pool, 40, 10, None).await,
    ];
    day(&pool, &segments).await;
    assert_eq!(look(50).await, [], "two walks are no proof");
    segments.push(walked(&pool, 60, 10, None).await);
    day(&pool, &segments).await;
    assert_eq!(look(70).await, [no_gps(3)]);
    segments.push(walked(&pool, 80, 10, None).await);
    day(&pool, &segments).await;
    assert_eq!(look(90).await, [], "told already");
    day(&pool, &segments[..3]).await;
    assert_eq!(look(91).await, [], "fewer walks are no sign that it works");

    walked(&pool, 100, 5, Some(4)).await;
    assert_eq!(look(105).await, [taken_back("phone-gps")]);
    assert_eq!(look(106).await, [], "taken back already");

    let again = [
        walked(&pool, 110, 10, None).await,
        walked(&pool, 130, 10, None).await,
        walked(&pool, 150, 10, None).await,
    ];
    day(&pool, &again).await;
    assert_eq!(look(160).await, [no_gps(3)], "dead again");
    assert_eq!(
        look(300).await,
        [posted(
            "phone-silence",
            "No position since 11:39",
            "Is OwnTracks running on your phone?"
        )],
        "silent too: the one leaves the other be"
    );
}

/// What was told of the silence cannot be read: the run says so, and tells of the GPS all the
/// same.
#[tokio::test]
async fn one_that_fails_does_not_keep_the_other_from_being_told() {
    let (pool, _turn) = crate::database().await;
    clean(&pool).await;
    let (s, cfg) = stand_in().await;
    let http = backend::http::client().expect("client");
    let ntfy = Ntfy {
        http: &http,
        cfg: &cfg,
    };

    let segments = [
        walked(&pool, 0, 10, Some(5)).await,
        walked(&pool, 20, 10, None).await,
        walked(&pool, 40, 10, None).await,
        walked(&pool, 60, 10, None).await,
    ];
    day(&pool, &segments).await;
    backend::sync_state::set_with(&pool, "tester", "phone_silence_told", "never")
        .await
        .expect("set");
    let why = tell(&pool, &ntfy, PAGE, T + 70 * MIN)
        .await
        .expect_err("unreadable")
        .to_string();
    assert!(why.contains("phone_silence_told"), "{why}");
    assert_eq!(s.asked(), [no_gps(3)]);
}
