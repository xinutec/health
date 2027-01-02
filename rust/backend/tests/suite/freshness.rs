//! The freshness check must fail, not only pass: in prod it usually passes.

use backend::freshness::{FRESHNESS, phone_reason, stale_reason};

#[test]
fn a_stream_within_its_bound_is_fine() {
    assert!(stale_reason("daily_activity", Some(0)).is_none());
    assert!(stale_reason("daily_activity", Some(3)).is_none());
    assert!(stale_reason("body", Some(10)).is_none());
}

/// The bound is a maximum, so one day past it must fire. An off-by-one here
/// would let a stream sit a day stale forever without a word.
#[test]
fn one_day_past_the_bound_fires() {
    let why = stale_reason("daily_activity", Some(4)).expect("4 > 3 must be stale");
    assert!(why.contains("daily_activity"), "{why}");
    assert!(why.contains("4 days behind"), "{why}");
}

/// An empty table is maximally stale, not skippable. `MAX()` over no rows is
/// NULL; treating that as "no data to judge" would let a stream that never
/// arrived at all pass.
#[test]
fn an_empty_table_is_stale_not_skipped() {
    let why = stale_reason("sleep", None).expect("an empty table must be stale");
    assert!(why.contains("EMPTY"), "{why}");
}

/// A table with no bound is unwatched, which is a failure and not a pass —
/// otherwise adding a stream to the query and forgetting the bound produces a
/// green check over a stream nobody is looking at.
#[test]
fn a_table_without_a_bound_is_a_failure() {
    let why = stale_reason("a_table_nobody_budgeted", Some(0)).expect("unbudgeted must fail");
    assert!(why.contains("no freshness bound"), "{why}");
}

/// `body` needs its own bound: it was 10 days behind and healthy when
/// measured, so the daily bound of 3 would have it screaming permanently. An
/// alarm that cries wolf gets muted, which is worse than no alarm.
#[test]
fn body_is_not_held_to_the_daily_bound() {
    assert!(stale_reason("body", Some(10)).is_none());
    assert!(stale_reason("breathing_rate", Some(10)).is_some());
}

/// Every bound records the observation it came from, so a chosen bound can be
/// told apart from an invented one.
#[test]
fn every_bound_records_why() {
    for f in FRESHNESS {
        assert!(f.why.len() > 20, "{} has no reason recorded", f.table);
        assert!(f.max_lag_days > 0, "{} has a nonsense bound", f.table);
    }
}

/// A `daily_activity` row can exist without Google's columns, passing the
/// table-level check with no step count, so those columns are watched by name.
mod a_migrated_column_is_watched_separately_from_its_table {
    use backend::freshness::{FRESHNESS, stale_reason};

    #[test]
    fn the_column_has_its_own_bound() {
        assert!(
            FRESHNESS.iter().any(|f| f.table == "daily_activity.steps"),
            "the column Google took over must be budgeted, or nobody watches it"
        );
    }

    /// The point of the separate entry: the table can be perfectly fresh while
    /// the column is days behind, and only the second reading is a problem.
    #[test]
    fn a_fresh_table_does_not_excuse_a_stale_column() {
        assert!(stale_reason("daily_activity", Some(0)).is_none());
        let why = stale_reason("daily_activity.steps", Some(4))
            .expect("steps 4 days behind must be stale even when the table is current");
        assert!(why.contains("daily_activity.steps"), "{why}");
    }

    /// NULL means no row has ever carried a step count, which is the shape of
    /// a cutover that switched Fitbit off and never switched Google on.
    #[test]
    fn never_populated_is_stale_not_skipped() {
        let why = stale_reason("daily_activity.steps", None).expect("must be stale");
        assert!(why.contains("EMPTY"), "{why}");
    }
}

/// The phone reports once an hour even at night, and may miss one: two hours without a fix
/// are its last word, where the other streams have days.
#[test]
fn a_silent_phone_is_stale_within_hours() {
    backend::lean::init().expect("lean host");
    let last = 1_770_000_000;
    assert_eq!(phone_reason(Some(last), last + 7_200).expect("judge"), None);
    let why = phone_reason(Some(last), last + 38 * 3_600)
        .expect("judge")
        .expect("38 hours without a fix are a silence");
    assert!(why.contains("38 hours"), "{why}");
    assert!(why.contains("2026-02-02 02:40 UTC"), "{why}");
    let never = phone_reason(None, last)
        .expect("judge")
        .expect("no fix at all is stale");
    assert!(never.contains("EMPTY"), "{never}");
}

/// The reason says since when and how many walks; two walks are no proof, and a phone that
/// never sent a speed is not judged.
#[test]
fn a_dead_gps_is_named_with_its_last_speed() {
    use backend::freshness::gps_reason;
    use backend::lean::LastSpeed;
    backend::lean::init().expect("lean host");
    let after = |walks| {
        let ts = 1_770_000_000;
        gps_reason(Some(LastSpeed { ts, walks })).expect("judge")
    };
    assert_eq!(gps_reason(None).expect("judge"), None);
    assert_eq!(after(2), None);
    let why = after(3).expect("three walks");
    assert!(why.contains("2026-02-02 02:40 UTC"), "{why}");
    assert!(why.contains("3 walks"), "{why}");
}

/// A stream that stays stale for weeks must not hide that no message would reach the phone,
/// nor the other way round.
#[test]
fn no_problem_hides_another() {
    use backend::freshness::verdict;
    let stale = ["phone GPS".to_string(), "sleep".to_string()];
    let broken = anyhow::anyhow!("401 Unauthorized");
    assert!(verdict(&[], None).is_ok());
    let both = verdict(&stale, Some(&broken))
        .expect_err("two problems")
        .to_string();
    assert!(
        both.contains("2 stream(s) not arriving: phone GPS, sleep"),
        "{both}"
    );
    assert!(
        both.contains("no message would reach the phone: 401"),
        "{both}"
    );
    assert!(verdict(&stale, None).is_err());
    assert!(verdict(&[], Some(&broken)).is_err());
}
