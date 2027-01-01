//! A phone whose GPS is dead goes on sending positions, by Wi-Fi and cell: which walks say so.

use backend::freshness::{gps_reason, walks_without_speed};
use serde_json::{Value, json};
use sqlx::MySqlPool;

/// A summer's day, 08:00 UTC.
const T: i64 = 1_782_892_800;
const MIN: i64 = 60;

/// A fix each minute of a walk, with a speed or without.
async fn walked(pool: &MySqlPool, from: i64, minutes: i64, speed: Option<i16>) -> Value {
    for m in 0..minutes {
        sqlx::query(
            "INSERT INTO motion_log (user_id, ts, lat, lon, vel) VALUES ('walker', ?, 51.5, -0.1, ?)",
        )
        .bind(from + m * MIN)
        .bind(speed)
        .execute(pool)
        .await
        .expect("a fix");
    }
    json!({"mode": "walking", "startTs": from, "endTs": from + minutes * MIN})
}

/// The day as the decoder stored it.
async fn day(pool: &MySqlPool, segments: &[Value]) {
    sqlx::query(
        "REPLACE INTO decoded_days (user_id, date, classifier_version, segments_json) \
         VALUES ('walker', DATE(FROM_UNIXTIME(?)), 1, ?)",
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
    for sql in [
        "DELETE FROM motion_log WHERE user_id = 'walker'",
        "DELETE FROM decoded_days WHERE user_id = 'walker'",
    ] {
        sqlx::query(sql).execute(&pool).await.expect("clean");
    }
    let seen = async || walks_without_speed(&pool, "walker").await.expect("ask");
    assert_eq!(seen().await, None, "a phone that never sent a speed");

    let alive = walked(&pool, T, 10, Some(5)).await;
    let last = T + 9 * MIN;
    let mut segments = vec![
        alive,
        json!({"mode": "stationary", "startTs": T + 10 * MIN, "endTs": T + 60 * MIN}),
        walked(&pool, T + 60 * MIN, 4, None).await,
        walked(&pool, T + 70 * MIN, 10, None).await,
        json!({"mode": "walking", "startTs": T + 85 * MIN, "endTs": T + 95 * MIN}),
        walked(&pool, T + 100 * MIN, 10, None).await,
    ];
    day(&pool, &segments).await;
    assert_eq!(seen().await, Some((last, 2)));
    assert_eq!(gps_reason(seen().await), None);

    segments.push(walked(&pool, T + 120 * MIN, 10, None).await);
    day(&pool, &segments).await;
    assert_eq!(seen().await, Some((last, 3)));
    assert!(gps_reason(seen().await).is_some());

    segments.push(walked(&pool, T + 140 * MIN, 10, Some(4)).await);
    day(&pool, &segments).await;
    assert_eq!(seen().await, Some((T + 149 * MIN, 0)));
    assert_eq!(gps_reason(seen().await), None);
}
