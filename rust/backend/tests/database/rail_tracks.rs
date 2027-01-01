//! Which of the older days the nightly rail job looks at, and when.

use std::collections::BTreeMap;

use backend::rail_route::{OLDER_DAY_EVERY, older_days};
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
