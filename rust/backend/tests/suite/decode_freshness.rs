//! `decode_freshness`: what a day's inputs reach, when a decode stands, and the
//! queue key.
use backend::decode_freshness::{
    Freshness, MOVING_REFRESH_S, Reach, VIEW_REFRESH_S, behind_the_phone, judge, now_behind,
    parse_key, queue_key, reach, stands,
};

#[test]
fn the_reach_is_the_watch_while_it_syncs() {
    // Today: the watch synced an hour ago, so the steps stop there. The phone
    // has reported since, but within two sync periods: a late sync, not silence.
    assert_eq!(
        reach(100_000, Some(50_000), Some(51_000), 60_000),
        Reach {
            inputs: 50_000,
            steps: 50_000,
            over: false
        }
    );
    // A past day the watch has synced beyond: its end.
    assert_eq!(
        reach(10_000, Some(20_000), Some(30_000), 30_000),
        Reach {
            inputs: 10_000,
            steps: 10_000,
            over: true
        }
    );
    // No sync on record: the fixes, complete to now.
    assert_eq!(
        reach(10_000, None, None, 6_000),
        Reach {
            inputs: 6_000,
            steps: 6_000,
            over: false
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
            steps: 50_000,
            over: false
        }
    );
    // The decode from before he left is stale, and one from a sync period ago
    // is too; one within the period stands.
    assert!(!stands(50_000, Some(50_000), None, out));
    assert!(!stands(59_900, Some(50_000), None, out));
    assert!(stands(60_000, Some(50_000), None, out));
    // A phone that is silent too leaves the watch's reach.
    assert_eq!(
        reach(100_000, Some(50_000), Some(49_000), 61_000),
        Reach {
            inputs: 50_000,
            steps: 50_000,
            over: false
        }
    );
    // The day ends with the watch still away: it stands decoded to its end.
    let ended = reach(100_000, Some(50_000), Some(120_000), 130_000);
    assert_eq!(
        ended,
        Reach {
            inputs: 100_000,
            steps: 50_000,
            over: true
        }
    );
    assert!(stands(100_000, Some(50_000), None, ended));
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
            steps: 60_500,
            over: false
        }
    );
    assert!(!stands(60_800, Some(50_000), None, back));
    assert!(stands(60_500, Some(60_500), None, back));
    // A row from before the steps were recorded apart saw them to its
    // `inputs_through`.
    assert!(stands(60_500, None, None, back));
    assert!(!stands(50_000, None, None, back));
}

#[test]
fn a_decode_of_a_day_in_progress_does_not_outlive_the_day() {
    // Decoded at 60 000 through its last observation, the watch in step. While
    // the day goes on it stands like any other.
    let going = reach(100_000, Some(60_000), Some(60_000), 60_100);
    assert!(stands(60_000, Some(60_000), Some(59_940), going));
    // The day ends and the watch never syncs again: nothing else would call
    // the decode stale, and it stops short of the day's end.
    let ended = reach(100_000, Some(60_000), Some(60_000), 100_000);
    assert!(ended.over);
    assert!(!stands(60_000, Some(60_000), Some(59_940), ended));
    // A whole-day decode with the same reach stands.
    assert!(stands(60_000, Some(60_000), None, ended));
}

#[test]
fn a_read_finds_a_day_in_progress_behind_once_the_phone_is_ahead() {
    // Decoded to 60 000 and the phone has gone on: a reader waits for the
    // watch no longer than `VIEW_REFRESH_S`.
    assert!(!behind_the_phone(
        Some(60_000),
        Some(60_000 + VIEW_REFRESH_S - 1)
    ));
    assert!(behind_the_phone(
        Some(60_000),
        Some(60_000 + VIEW_REFRESH_S)
    ));
    // A whole-day decode has no end to be behind, and no fix is no news.
    assert!(!behind_the_phone(None, Some(999_999)));
    assert!(!behind_the_phone(Some(60_000), None));
}

#[test]
fn now_is_decoded_again_sooner_while_the_owner_moves() {
    let end = Some(60_000);
    // On the way: a minute ahead is behind.
    assert!(now_behind(end, Some(60_000 + MOVING_REFRESH_S), true));
    assert!(!now_behind(end, Some(60_000 + MOVING_REFRESH_S - 1), true));
    // Staying: a reader's measure, as for any read.
    assert!(!now_behind(end, Some(60_000 + MOVING_REFRESH_S), false));
    assert!(now_behind(end, Some(60_000 + VIEW_REFRESH_S), false));
    assert!(!now_behind(None, Some(999_999), true));
}

#[test]
fn a_day_of_another_version_is_missing_however_old() {
    // A day long over, the watch and the phone years past it.
    let past = reach(10_000, Some(90_000_000), Some(90_000_000), 90_000_000);
    assert_eq!(judge(None, past, None), Freshness::Missing);
    let whole = (Some(10_000), Some(10_000), None);
    assert_eq!(judge(Some(whole), past, None), Freshness::Current);
    // Decoded while in progress, or before decodes recorded what they saw.
    let begun = (Some(8_000), Some(8_000), Some(8_000));
    assert_eq!(judge(Some(begun), past, None), Freshness::Stale);
    assert_eq!(
        judge(Some((None, None, None)), past, None),
        Freshness::Stale
    );
    // In progress: it stands for the watch, and is stale to who reads it.
    let today = reach(100_000, Some(50_000), Some(51_000), 52_000);
    let now = (Some(50_000), Some(50_000), Some(50_000));
    assert_eq!(judge(Some(now), today, None), Freshness::Current);
    let fix = Some(50_000 + VIEW_REFRESH_S);
    assert_eq!(judge(Some(now), today, fix), Freshness::Stale);
}

#[test]
fn a_key_round_trips() {
    assert_eq!(
        parse_key(&queue_key("u", "2026-10-25")),
        Some(("u".into(), "2026-10-25".into()))
    );
    assert_eq!(parse_key("no-separator"), None);
}
