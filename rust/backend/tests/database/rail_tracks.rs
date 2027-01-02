//! Which of the older days the nightly rail job looks at, and when; and how much of the
//! railway a route may read.

use std::collections::BTreeMap;

use backend::rail_route::{OLDER_DAY_EVERY, network, older_days};
use chrono::{Days, NaiveDate};

fn day(d: u32) -> NaiveDate {
    NaiveDate::from_ymd_opt(2026, 3, 1).expect("a date") + Days::new(u64::from(d))
}

/// Every stored day before the window has its turn once in `OLDER_DAY_EVERY` nights,
/// and the nights share them out; a day in the window has none.
#[tokio::test]
async fn an_older_day_has_its_turn_once_a_round() {
    let (pool, _turn) = crate::database().await;
    sqlx::query("DELETE FROM decoded_days")
        .execute(&pool)
        .await
        .expect("clean");
    for d in 0..50 {
        sqlx::query(
            "INSERT INTO decoded_days (user_id, date, classifier_version, segments_json) \
             VALUES ('someone', ?, 1, '[]')",
        )
        .bind(day(d).to_string())
        .execute(&pool)
        .await
        .expect("a stored day");
    }
    let mut turns: BTreeMap<String, u32> = BTreeMap::new();
    for night in 0..u32::try_from(OLDER_DAY_EVERY).expect("a few") {
        let days = older_days(&pool, "someone", day(40), day(50 + night))
            .await
            .expect("the older days");
        assert!(
            (2..=3).contains(&days.len()),
            "40 days over 14 nights: {days:?}"
        );
        for d in days {
            *turns.entry(d).or_default() += 1;
        }
    }
    let all: BTreeMap<String, u32> = (0..40).map(|d| (day(d).to_string(), 1)).collect();
    assert_eq!(turns, all);
    assert!(
        older_days(&pool, "another", day(40), day(50))
            .await
            .expect("none")
            .is_empty()
    );
}

/// The page's server has room for a city's rails and not for a country's: a route that needs
/// more ways than it may read is given up, and the nightly job reads it whole.
#[tokio::test]
async fn a_route_reads_no_more_rails_than_it_may() {
    let (pool, _turn) = crate::database().await;
    for sql in ["DELETE FROM osm_lines", "DELETE FROM osm_points"] {
        sqlx::query(sql).execute(&pool).await.expect("clean");
    }
    for id in 0..5 {
        let lat = 51.5 + f64::from(id) * 0.001;
        sqlx::query(
            "INSERT INTO osm_lines (osm_id, osm_type, feature_type, subtype, geom) \
             VALUES (?, 'way', 'railway', 'rail', ST_GeomFromText(?, 4326))",
        )
        .bind(id)
        .bind(format!("LINESTRING(-0.1 {lat}, -0.101 {lat})"))
        .execute(&pool)
        .await
        .expect("a way");
    }
    let ride = [vec![(51.5, -0.1), (51.503, -0.1)]];
    let whole = network(&pool, "A → B", &ride, usize::MAX)
        .await
        .expect("read");
    assert_eq!((whole.lines.len(), whole.too_long), (5, false));
    let most = network(&pool, "A → B", &ride, 5).await.expect("read");
    assert_eq!((most.lines.len(), most.too_long), (5, false));
    let cut = network(&pool, "A → B", &ride, 4).await.expect("read");
    assert!(cut.too_long);
}
