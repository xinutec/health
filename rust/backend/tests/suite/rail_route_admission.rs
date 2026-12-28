//! `rail_route::Admission` — which offered labels the same-day fill takes.

use std::time::{Duration, Instant};

use backend::rail_route::{Admission, REFUSED_FOR};

#[test]
fn a_label_is_taken_once_until_it_is_done() {
    let mut a = Admission::default();
    let t = Instant::now();
    assert!(a.admit("A → B · L", t));
    // A second fold offers the same leg while the first is queued.
    assert!(!a.admit("A → B · L", t));
    // Another label is independent.
    assert!(a.admit("B → C", t));
    a.finish("A → B · L", false, t);
    assert!(a.admit("A → B · L", t));
}

#[test]
fn a_refused_label_waits_its_time_and_is_then_tried_again() {
    let mut a = Admission::default();
    let t = Instant::now();
    assert!(a.admit("A → B", t));
    a.finish("A → B", true, t);
    assert!(!a.admit("A → B", t + REFUSED_FOR - Duration::from_secs(1)));
    assert!(a.admit("A → B", t + REFUSED_FOR));
}

#[test]
fn a_fill_clears_an_earlier_refusal() {
    let mut a = Admission::default();
    let t = Instant::now();
    a.admit("A → B", t);
    a.finish("A → B", true, t);
    let later = t + REFUSED_FOR;
    assert!(a.admit("A → B", later));
    a.finish("A → B", false, later);
    assert!(a.admit("A → B", later));
}

/// The rails between two fixes are read as far aside as a line that turns a
/// right angle between them can run; past the widest box, boxes overlap.
#[test]
fn a_gap_widens_the_corridor() {
    use backend::rail_route::{
        RAIL_CORRIDOR_MARGIN_M, RAIL_CORRIDOR_MAX_M, band_for, corridor_boxes,
    };
    assert_eq!(band_for(0.0), RAIL_CORRIDOR_MARGIN_M);
    assert_eq!(band_for(6_000.0), 3_000.0 + RAIL_CORRIDOR_MARGIN_M);
    assert_eq!(band_for(335_000.0), RAIL_CORRIDOR_MAX_M);

    let deg = |m: f64| m / 111_320.0;
    let k = 48.0_f64.to_radians().cos();
    let read = |boxes: &[(f64, f64, f64)], (lat, lon): (f64, f64)| {
        boxes.iter().any(|(la, lo, h)| {
            (lat - la).abs() <= deg(*h) && (lon - lo).abs() * lat.to_radians().cos() <= deg(*h)
        })
    };
    // 5 km north, then 5 km east, with no fix at the corner.
    let (from, corner) = ((48.0, 2.0), (48.0 + deg(5_000.0), 2.0));
    let to = (corner.0, 2.0 + deg(5_000.0) / k);
    let boxes = corridor_boxes(&[vec![from, to]]);
    assert!([from, corner, to].iter().all(|p| read(&boxes, *p)));

    // A 111 km gap: neighbouring centres no further apart than 1.5 bands.
    let boxes = corridor_boxes(&[vec![(48.0, 2.0), (49.0, 2.0)]]);
    assert!(boxes.iter().all(|b| b.2 == RAIL_CORRIDOR_MAX_M));
    assert!(
        boxes
            .windows(2)
            .all(|w| w[1].0 - w[0].0 <= deg(1.5 * RAIL_CORRIDOR_MAX_M) + 1e-9)
    );
    assert_eq!(corridor_boxes(&[vec![(48.0, 2.0)]]).len(), 1);
}

/// A ride's rails run from the station its label boards at to the one it
/// alights at, whichever of the fixes come near them. A name shared by several
/// stations is the one nearest that end of the ride.
#[test]
fn the_corridor_runs_from_station_to_station() {
    use backend::rail_route::{station_to_station, stations_of};
    assert_eq!(stations_of("A → B · L"), Some(("A", "B")));
    assert_eq!(stations_of("A → B"), Some(("A", "B")));
    assert_eq!(stations_of("unknown_rail"), None);

    let ride = vec![(51.50, -0.10), (51.52, -0.12)];
    let boards = [(55.9, -4.3), (51.48, -0.09)];
    let alights = [(51.54, -0.14)];
    assert_eq!(
        station_to_station(std::slice::from_ref(&ride), &boards, &alights),
        [vec![(51.48, -0.09), ride[0], ride[1], (51.54, -0.14)]]
    );
    assert_eq!(
        station_to_station(std::slice::from_ref(&ride), &[], &[]),
        [ride]
    );

    // All of it under ground: the two stations, where the names lie closest.
    assert_eq!(
        station_to_station(&[Vec::new()], &boards, &alights),
        [vec![(51.48, -0.09), (51.54, -0.14)]]
    );
    assert_eq!(
        station_to_station(&[Vec::new()], &boards, &[]),
        [Vec::new()]
    );
}

/// Cut as often as a read overflows, a track ends in its stretches, each once:
/// no pair of neighbouring points falls between two parts.
#[test]
fn a_track_cut_in_halves_keeps_every_stretch() {
    use backend::rail_route::halves;
    let track: Vec<u32> = (0..23).collect();
    let mut parts = vec![track.as_slice()];
    let mut stretches = Vec::new();
    while let Some(part) = parts.pop() {
        match halves(part) {
            Some((first, rest)) => parts.extend([rest, first]),
            None => stretches.push(part.to_vec()),
        }
    }
    let all: Vec<Vec<u32>> = track.windows(2).map(<[u32]>::to_vec).collect();
    assert_eq!(stretches, all);
    assert!(halves(&track[..2]).is_none() && halves(&track[..1]).is_none());
    assert!(halves::<u32>(&[]).is_none());
}
