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

/// A ride's corridor: a narrow band where fixes are half a minute apart, a
/// wide one across a gap, the boxes overlapping all along it.
#[test]
fn a_gap_widens_the_corridor() {
    use backend::rail_route::{
        RAIL_CORRIDOR_MARGIN_M, RAIL_CORRIDOR_MAX_M, band_for, corridor_boxes,
    };
    assert_eq!(band_for(2_000.0), RAIL_CORRIDOR_MARGIN_M);
    assert_eq!(band_for(100_000.0), 10_000.0);
    assert_eq!(band_for(335_000.0), RAIL_CORRIDOR_MAX_M);
    // 2 km between the first two fixes, then a 1° (111 km) gap north.
    let ride = vec![(48.0, 2.0), (48.018, 2.0), (49.018, 2.0)];
    let boxes = corridor_boxes(&[ride]);
    let gap: Vec<_> = boxes.iter().filter(|b| b.0 > 48.018 + 1e-9).collect();
    assert!(gap.iter().all(|b| (b.2 - 11_132.0).abs() < 1.0), "{gap:?}");
    // Neighbouring centres on the gap no further apart than 1.5 band widths.
    let lats: Vec<f64> = boxes
        .iter()
        .filter(|b| b.2 > 10_000.0)
        .map(|b| b.0)
        .collect();
    assert!(
        lats.windows(2)
            .all(|w| (w[1] - w[0]) * 111_320.0 <= 1.5 * 11_132.0 + 1.0)
    );
    assert!(corridor_boxes(&[vec![(48.0, 2.0)]]).len() == 1);
}
