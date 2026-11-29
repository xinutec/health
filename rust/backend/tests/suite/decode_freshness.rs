//! `decode_freshness`: what a day's inputs reach, when a decode stands, and the
//! queue key.
use backend::decode_freshness::{Reach, parse_key, queue_key, reach, stands};

#[test]
fn the_reach_is_the_watch_while_it_syncs() {
    // Today: the watch synced an hour ago, so the steps stop there. The phone
    // has reported since, but within two sync periods: a late sync, not silence.
    assert_eq!(
        reach(100_000, Some(50_000), Some(51_000), 60_000),
        Reach {
            inputs: 50_000,
            steps: 50_000
        }
    );
    // A past day the watch has synced beyond: its end.
    assert_eq!(
        reach(10_000, Some(20_000), Some(30_000), 30_000),
        Reach {
            inputs: 10_000,
            steps: 10_000
        }
    );
    // No sync on record: the fixes, complete to now.
    assert_eq!(
        reach(10_000, None, None, 6_000),
        Reach {
            inputs: 6_000,
            steps: 6_000
        }
    );
}

#[test]
fn a_watch_left_at_home_does_not_stop_the_day() {
    // The watch synced at 50 000 and was left behind; the phone has reported for
    // three hours since. The day goes on by the phone, its steps unknown past
    // the sync.
    let out = reach(100_000, Some(50_000), Some(60_800), 61_000);
    assert_eq!(
        out,
        Reach {
            inputs: 60_800,
            steps: 50_000
        }
    );
    // The decode from before he left is stale, and one from a sync period ago
    // is too; one within the period stands.
    assert!(!stands(50_000, Some(50_000), out));
    assert!(!stands(59_900, Some(50_000), out));
    assert!(stands(60_000, Some(50_000), out));
    // A phone that is silent too leaves the watch's reach.
    assert_eq!(
        reach(100_000, Some(50_000), Some(49_000), 61_000),
        Reach {
            inputs: 50_000,
            steps: 50_000
        }
    );
    // The day ends with the watch still away: it stands decoded to its end.
    let ended = reach(100_000, Some(50_000), Some(120_000), 130_000);
    assert_eq!(
        ended,
        Reach {
            inputs: 100_000,
            steps: 50_000
        }
    );
    assert!(stands(100_000, Some(50_000), ended));
}

#[test]
fn the_watch_coming_back_decodes_the_day_again() {
    // Decoded by the phone to 60 800 with the watch's steps to 50 000. The watch
    // then syncs at 60 500 — earlier than the decode's own reach, as a sync
    // recorded late is. Its steps are new all the same.
    let back = reach(100_000, Some(60_500), Some(61_000), 61_200);
    assert_eq!(
        back,
        Reach {
            inputs: 60_500,
            steps: 60_500
        }
    );
    assert!(!stands(60_800, Some(50_000), back));
    assert!(stands(60_500, Some(60_500), back));
    // A row from before the steps were recorded apart saw them to its
    // `inputs_through`.
    assert!(stands(60_500, None, back));
    assert!(!stands(50_000, None, back));
}

#[test]
fn a_key_round_trips() {
    assert_eq!(
        parse_key(&queue_key("u", "2026-10-25")),
        Some(("u".into(), "2026-10-25".into()))
    );
    assert_eq!(parse_key("no-separator"), None);
}
