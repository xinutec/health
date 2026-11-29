//! `backend::fetch_queue`: how long a failed key rests.

use backend::fetch_queue::{RETRY_BASE_S, RETRY_CAP_S, RETRY_FACTOR, retry_wait_s};

/// The first failure rests the base wait and each later one longer, never past
/// the cap.
#[test]
fn the_rest_grows_to_the_cap_and_stays() {
    assert_eq!(retry_wait_s(0), RETRY_BASE_S);
    assert_eq!(retry_wait_s(1), RETRY_BASE_S * RETRY_FACTOR);
    let mut last = 0;
    for attempts in 0..200 {
        let wait = retry_wait_s(attempts);
        assert!(wait >= last && wait <= RETRY_CAP_S, "{attempts}: {wait}");
        last = wait;
    }
    assert_eq!(last, RETRY_CAP_S);
    assert_eq!(retry_wait_s(i32::MAX), RETRY_CAP_S);
}

/// The five attempts that used to retire a key now end inside an afternoon, so
/// an outage of hours is outlasted with attempts to spare; the old count ran
/// out six minutes into one.
#[test]
fn five_attempts_outlast_an_outage_of_hours() {
    let through_five: i64 = (0..5).map(retry_wait_s).sum();
    assert!(through_five > 4 * 3600, "{through_five}s");
    assert!(through_five < 86_400, "{through_five}s");
}

/// A row written by a release (`attempts` back to zero, or below by a bug) rests
/// the base wait.
#[test]
fn a_negative_count_rests_the_base_wait() {
    assert_eq!(retry_wait_s(-3), RETRY_BASE_S);
}
