//! How often a phone is told to look for itself, never to stop: a missing
//! journey is a hole in the record, a flat battery is not, so Significant mode is
//! never pushed. Pinned: the locate interval inside Move, and the hourly night.

use backend::lean::{self, LastSpeed, OwntracksFix, PhoneWord};

fn init() {
    lean::init().expect("lean host");
}

fn fix(ts: i64, lat: f64, lon: f64) -> OwntracksFix {
    OwntracksFix {
        ts,
        lat,
        lon,
        vel: None,
        trigger: None,
        monitoring_mode: None,
    }
}

/// Ten minutes of standing still, in Move mode.
fn standstill() -> Vec<OwntracksFix> {
    (0..11)
        .map(|i| {
            let mut f = fix(1000 + i * 60, 51.5, -0.1);
            f.monitoring_mode = Some(2);
            f
        })
        .collect()
}

/// A single fast fix escalates with no history. Boarding a train must not
/// wait for a trajectory to accumulate.
#[test]
fn high_speed_escalates_on_one_fix() {
    init();
    let mut f = fix(1000, 51.5, -0.1);
    f.vel = Some(100.0);
    f.monitoring_mode = Some(1);
    let d = lean::owntracks_config(&[f], None, Some(12)).expect("decide");
    assert_eq!(d.profile, "transit-fast");
    assert_eq!(d.monitoring, 2);
    assert_eq!(d.move_mode_locator_interval, Some(10));
}

/// The standstill never demotes. Ten minutes still by day, with any history:
/// the phone keeps its Move profile. Answering "stationary" here costs walks.
#[test]
fn a_standstill_by_day_keeps_move_mode() {
    init();
    let d = lean::owntracks_config(&standstill(), Some("walking"), Some(12)).expect("decide");
    assert_eq!(d.profile, "walking");
    assert_eq!(d.monitoring, 2, "monitoring must stay Move");
}

/// The first fix puts the phone in Move: every answer is a push, so a
/// Significant default would hit a walking phone after every restart.
#[test]
fn a_first_fix_pushes_move_mode() {
    init();
    let d = lean::owntracks_config(&[], None, None).expect("decide");
    assert_eq!(d.profile, "walking");
    assert_eq!(d.monitoring, 2);
    assert_eq!(d.move_mode_locator_interval, Some(30));
}

/// At night a still phone locates once an hour — still in Move mode.
#[test]
fn a_still_phone_at_night_locates_hourly() {
    init();
    let d = lean::owntracks_config(&standstill(), Some("walking"), Some(2)).expect("decide");
    assert_eq!(d.profile, "night");
    assert_eq!(d.monitoring, 2, "night is an interval, not a pause");
    assert_eq!(d.move_mode_locator_interval, Some(3600));
}

/// The night window ends at 06:00 local: the next fix showing anything gets the
/// day's cadence, not another silent hour.
#[test]
fn six_in_the_morning_is_not_night() {
    init();
    let mut history = standstill();
    history.push({
        let mut f = fix(1000 + 11 * 60, 51.5002, -0.1);
        f.monitoring_mode = Some(2);
        f
    });
    let d = lean::owntracks_config(&history, Some("night"), Some(6)).expect("decide");
    assert_ne!(d.move_mode_locator_interval, Some(3600));
}

/// A night walk seen at the hourly fix is answered with the walking cadence
/// at once: displacement counts as motion when `vel` is missing.
#[test]
fn motion_at_night_returns_to_walking_cadence() {
    init();
    let mut a = fix(1000, 51.5, -0.1);
    a.monitoring_mode = Some(2);
    let mut b = fix(1000 + 3600, 51.53, -0.1);
    b.monitoring_mode = Some(2);
    let d = lean::owntracks_config(&[a, b], Some("night"), Some(3)).expect("decide");
    assert_eq!(d.profile, "walking");
    assert_eq!(d.move_mode_locator_interval, Some(30));
}

/// Walking pace without straightness is a stationary phone's GPS noise, not a
/// walk: the profile is refined to nothing, so whatever was decided last holds.
#[test]
fn wandering_at_walking_pace_is_not_walking() {
    init();
    // Four minutes of jitter around one point, in Move mode: some path length,
    // almost no net displacement.
    let mut history = Vec::new();
    for i in 0..9 {
        let mut f = fix(
            1000 + i * 30,
            51.5 + if i % 2 == 0 { 0.0003 } else { -0.0003 },
            -0.1,
        );
        f.monitoring_mode = Some(2);
        history.push(f);
    }
    let d = lean::owntracks_config(&history, Some("transit"), Some(12)).expect("decide");
    assert_eq!(d.profile, "transit", "jitter must not read as a walk");
}

/// Two of the hourly fixes asked for at night have not come: the phone is silent since the
/// last one. One that comes late is no silence.
#[test]
fn a_phone_is_silent_after_two_missed_hours() {
    init();
    let last = 1_770_000_000;
    let since = |now: i64| lean::phone_silent_since(last, now).expect("judge");
    assert_eq!(since(last + 30), None);
    assert_eq!(since(last + 2 * 3600), None);
    assert_eq!(since(last + 2 * 3600 + 1), Some(last));
}

/// The three words cross the wire: a silence told at night makes no sound, one told already
/// is not told again, and it is taken back once the phone sends.
#[test]
fn what_is_said_of_a_silent_phone() {
    init();
    let last = 1_770_000_000;
    let word = |after: i64, hour: Option<u32>, told: Option<i64>| {
        lean::phone_silence_word(last, last + after, hour, told).expect("judge")
    };
    let silent = |quiet| PhoneWord::Tell { since: last, quiet };
    assert_eq!(word(7_201, Some(14), None), silent(false));
    assert_eq!(word(7_201, Some(3), None), silent(true));
    assert_eq!(word(7_201, None, None), silent(false));
    assert_eq!(word(90_000, Some(14), Some(last)), PhoneWord::Nothing);
    assert_eq!(word(30, Some(14), Some(last - 90_000)), PhoneWord::TakeBack);
    assert_eq!(word(30, Some(14), None), PhoneWord::Nothing);
}

/// Three walks since the last speed say that the GPS is dead, and a later speed that it is
/// not; fewer walks than were told of are no such sign.
#[test]
fn what_is_said_of_a_dead_gps() {
    init();
    let ts = 1_770_000_000;
    let word = |walks: u64, hour: Option<u32>, told: Option<i64>| {
        lean::phone_gps_word(LastSpeed { ts, walks }, hour, told).expect("judge")
    };
    let dead = |quiet| PhoneWord::Tell { since: ts, quiet };
    assert_eq!(word(2, Some(14), None), PhoneWord::Nothing);
    assert_eq!(word(3, Some(14), None), dead(false));
    assert_eq!(word(3, Some(3), None), dead(true));
    assert_eq!(word(4, Some(14), Some(ts)), PhoneWord::Nothing);
    assert_eq!(word(2, Some(14), Some(ts)), PhoneWord::Nothing);
    assert_eq!(word(0, Some(14), Some(ts - 90_000)), PhoneWord::TakeBack);
}
