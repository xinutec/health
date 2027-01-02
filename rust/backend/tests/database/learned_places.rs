//! The list of places a day is read with.

use backend::classification_inputs::known_places;

const DAY: i64 = 86_400;
/// A midnight.
const D0: i64 = 20_000 * DAY;

/// An hour at a place, at so many o'clock.
async fn visit(pool: &sqlx::MySqlPool, place: i64, day: i64, hour: i64, north: f64) {
    sqlx::query(
        "INSERT INTO focus_visits (user_id, start_ts, end_ts, place_id, lat, lon) \
         VALUES ('someone', ?, ?, ?, ?, 2.5)",
    )
    .bind(D0 + day * DAY + hour * 3600)
    .bind(D0 + day * DAY + (hour + 1) * 3600)
    .bind(place)
    .bind(51.0 + north)
    .execute(pool)
    .await
    .expect("a visit");
}

/// Of a place: its number, where it lies, how often he was there, and its name.
fn told(places: &serde_json::Value) -> Vec<(i64, f64, i64, Option<&str>)> {
    places
        .as_array()
        .expect("a list")
        .iter()
        .map(|p| {
            (
                p["id"].as_i64().expect("id"),
                p["centroidLat"].as_f64().expect("lat"),
                p["visitCount"].as_i64().expect("visits"),
                p["amenityLabel"].as_str(),
            )
        })
        .collect()
}

/// Until visits are dated the rows stand as they are; then a day has the places of the half
/// year either side of it, each where those visits were, and nothing of its own.
#[tokio::test(flavor = "multi_thread")]
async fn a_day_is_read_with_what_other_days_taught() {
    backend::lean::init().expect("the Lean runtime must start");
    let (pool, _turn) = crate::database().await;
    for sql in [
        "DELETE FROM focus_places",
        "DELETE FROM focus_visits",
        "INSERT INTO focus_places (id, user_id, centroid_lat, centroid_lon, radius_m, \
           total_dwell_sec, visit_count, unique_days, first_seen_ts, last_seen_ts, amenity_label) \
         VALUES (1, 'someone', 51.5, 2.5, 25, 7200, 2, 2, 1, 2, 'Cafe'), \
                (2, 'someone', 51.7, 2.5, 25, 3600, 1, 1, 1, 2, 'Shop')",
    ] {
        sqlx::query(sql)
            .execute(&pool)
            .await
            .expect("clean and two places");
    }
    let on = |d: i64| (D0 + d * DAY, D0 + (d + 1) * DAY);

    let (from, to) = on(3);
    let rows = known_places(&pool, "someone", from, to)
        .await
        .expect("places");
    assert_eq!(
        told(&rows),
        [(1, 51.5, 2, Some("Cafe")), (2, 51.7, 1, Some("Shop"))]
    );

    visit(&pool, 1, 3, 12, 0.1).await;
    visit(&pool, 1, 5, 12, 0.2).await;
    visit(&pool, 1, 9, 12, 0.3).await;
    visit(&pool, 2, 3, 15, 0.9).await;
    let near = |places: &serde_json::Value| -> Vec<(i64, i64, i64)> {
        told(places)
            .iter()
            .map(|(id, lat, n, _)| (*id, (lat * 1000.0).round() as i64, *n))
            .collect()
    };
    let rows = known_places(&pool, "someone", from, to)
        .await
        .expect("places");
    assert_eq!(near(&rows), [(1, 51_250, 2)], "day 3, without its own");
    let (from, to) = on(4);
    let rows = known_places(&pool, "someone", from, to)
        .await
        .expect("places");
    assert_eq!(near(&rows), [(1, 51_200, 3), (2, 51_900, 1)]);
    // Half a year after the sixth day, the third day and the shop are forgotten.
    let (from, to) = on(186);
    let rows = known_places(&pool, "someone", from, to)
        .await
        .expect("places");
    assert_eq!(near(&rows), [(1, 51_300, 1)]);
    let (from, to) = on(700);
    let rows = known_places(&pool, "someone", from, to)
        .await
        .expect("places");
    assert_eq!(
        near(&rows),
        [(1, 51_200, 3), (2, 51_900, 1)],
        "a lone day has only them all"
    );
}

type Fix = (i64, f64, f64, Option<f64>);

/// A half hour at a place on a day, as the app reads it, and the fixes under it.
fn stop(day: i64, hour: i64, north_m: f64) -> ((i64, i64), Vec<Fix>) {
    let start = D0 + day * DAY + hour * 3600;
    let fixes = (0..30)
        .map(|i| (start + i * 60, 51.0 + north_m / 111_194.9, 2.5, Some(8.0)))
        .collect();
    ((start, start + 1800), fixes)
}

/// Learn the places of these days' stops as the weekly job does, the map calling the spots by
/// their order, and store them. Gives each place's number and how often he was there.
async fn learn(pool: &sqlx::MySqlPool, from: i64, days: &[(i64, i64, f64)]) -> Vec<(i64, i64)> {
    use backend::learned_places::{Called, rows, store, stretches, visits};
    sqlx::query("DELETE FROM decoded_days")
        .execute(pool)
        .await
        .expect("clean");
    let mut points = Vec::new();
    for (day, hour, north) in days {
        let ((start, end), fixes) = stop(*day, *hour, *north);
        points.extend(fixes);
        let segments = serde_json::json!([
            {"startTs": start - 600, "endTs": start, "mode": "walking", "placeId": null},
            {"startTs": start, "endTs": end, "mode": "stationary", "placeId": null},
            {"startTs": end, "endTs": end + 1200, "mode": "stationary", "waitStation": "Somewhere"},
        ]);
        sqlx::query(
            "INSERT INTO decoded_days (user_id, date, classifier_version, segments_json) \
             VALUES ('someone', DATE(FROM_UNIXTIME(?)), 1, ?)",
        )
        .bind(start)
        .bind(segments.to_string())
        .execute(pool)
        .await
        .expect("a decoded day");
    }
    let since = D0 + from * DAY;
    let kept: Vec<backend::lean::Visit> = visits(pool, "someone", 0, since)
        .await
        .expect("kept")
        .into_iter()
        .map(|(_, v)| v)
        .collect();
    let until = D0 + 400 * DAY;
    let found = backend::lean::focus_spots(&backend::lean::FocusInput {
        points: &points,
        read: &stretches(pool, "someone", since, until)
            .await
            .expect("the days as read"),
        kept: &kept,
        sleep_windows: &[],
        habits_from: since,
    })
    .expect("spots");
    let old = rows(pool, "someone").await.expect("rows");
    let learned = backend::lean::focus_join(&found.spots, &[], &[], &old, until).expect("places");
    let mut tx = pool.begin().await.expect("begin");
    store(&mut tx, "someone", &learned.places, &learned.gone, |p| {
        Called {
            label: Some(format!("Spot {}", p.spots[0].0)),
            ..Called::default()
        }
    })
    .await
    .expect("stored");
    tx.commit().await.expect("commit");
    sqlx::query_as::<_, (u32, i64)>(
        "SELECT place_id, COUNT(*) FROM focus_visits GROUP BY place_id ORDER BY place_id",
    )
    .fetch_all(pool)
    .await
    .expect("visits")
    .into_iter()
    .map(|(p, n)| (i64::from(p), n))
    .collect()
}

/// A relearning keeps the number of a place, adds its new visits to the kept ones once each,
/// and takes two places for one only when they are.
#[tokio::test(flavor = "multi_thread")]
async fn a_place_keeps_its_number_and_its_old_visits() {
    backend::lean::init().expect("the Lean runtime must start");
    let (pool, _turn) = crate::database().await;
    for sql in ["DELETE FROM focus_places", "DELETE FROM focus_visits"] {
        sqlx::query(sql).execute(&pool).await.expect("clean");
    }
    // A café and a shop 400 m apart.
    let first = learn(&pool, 0, &[(1, 9, 0.0), (2, 9, 1.0), (3, 9, 400.0)]).await;
    let [(cafe, 2), (shop, 1)] = first[..] else {
        panic!("two places: {first:?}")
    };
    // Later days alone are read again, and the earlier visits stand.
    let again = learn(&pool, 10, &[(11, 9, 2.0), (12, 9, 401.0), (13, 9, 3000.0)]).await;
    assert_eq!(again.len(), 3, "{again:?}");
    assert_eq!(&again[..2], [(cafe, 3), (shop, 2)]);
    // Once more over the same days changes nothing.
    let same = learn(&pool, 10, &[(11, 9, 2.0), (12, 9, 401.0), (13, 9, 3000.0)]).await;
    assert_eq!(same, again);
    // The rows say what the visits say.
    let rows: Vec<(u32, i32, i32, Option<String>)> = sqlx::query_as(
        "SELECT id, visit_count, unique_days, amenity_label FROM focus_places ORDER BY id",
    )
    .fetch_all(&pool)
    .await
    .expect("rows");
    assert_eq!(rows.len(), 3);
    assert_eq!((rows[0].1, rows[0].2), (3, 3));
    assert!(
        rows.iter()
            .all(|r| r.3.as_deref().is_some_and(|n| n.starts_with("Spot ")))
    );
}
