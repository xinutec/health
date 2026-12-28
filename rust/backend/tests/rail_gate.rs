//! The nightly rail job's tracks, replayed against the blessed ones.
//!
//! ```text
//!   tests/golden/rail/<route>.json  (its rides, and the rails along them)
//!        └→ Route::track → how found, length, metres run twice, fixes' distance,
//!                          metres short of its two stations
//!                          vs tests/golden/rail-baseline.json
//! ```
//!
//! A track is kept per label and drawn for every ride on it, so one wrong track
//! is wrong on many days. A route regresses when it loses its match or its
//! track, covers more ground twice, lies further from its fixes, ends further
//! from a station it names, or changes length. `RAIL_BLESS=1` rewrites the
//! baseline whole.
//!
//! A ride's fixes can begin a station on and end a station short, in a tunnel.
//! So each route is replayed once more with every ride cut short at both ends,
//! and its track must still run from station to station.
//!
//! The routes are `refresh-rail-routes --dry-run --dump`'s. A missing corpus
//! announces a skip. It prints metrics and station names, never a coordinate.

use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::Mutex;

use backend::rail_route::{Route, length_and_longest_km, median_distance_m, stations_of};
use serde::{Deserialize, Serialize};

const GOLDEN: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/golden/rail");
const BASELINE: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../tests/golden/rail-baseline.json"
);

/// Routes replayed at once. Each holds a Lean worker with one route's rails.
const WORKERS: usize = 3;

/// How a track was found, worst first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum How {
    None,
    Snapped,
    Matched,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Score {
    how: How,
    /// Why each fuller ride was not matched. Read by eye, not graded.
    refused: Vec<String>,
    km: f64,
    twice_m: f64,
    off_median_m: f64,
    /// From the station it boards at to its first point, and from its last to
    /// the one it alights at. None where the map has no station of that name.
    short_m: Option<(f64, f64)>,
}

/// Metres of a track that lie on ground it has already covered: samples 20 m
/// apart, each looking for one at least 60 m earlier along the track and within
/// a double track's width.
fn twice_m(path: &[(f64, f64)]) -> f64 {
    const STEP: f64 = 20.0;
    const NEAR: f64 = 16.0;
    const LAG: f64 = 60.0;
    let Some(&(lat0, _)) = path.first() else {
        return 0.0;
    };
    let k = lat0.to_radians().cos();
    let xy: Vec<(f64, f64)> = path
        .iter()
        .map(|&(la, lo)| (lo * 111_320.0 * k, la * 110_574.0))
        .collect();
    let cell = |v: f64| (v / STEP).floor() as i64;
    /// Where a sample lies, and how far along the track.
    struct At {
        x: f64,
        y: f64,
        along: f64,
    }
    let mut seen: HashMap<(i64, i64), Vec<At>> = HashMap::new();
    let (mut along, mut twice) = (0.0, 0.0);
    for w in xy.windows(2) {
        let ((ax, ay), (bx, by)) = (w[0], w[1]);
        let len = (bx - ax).hypot(by - ay);
        let n = (len / STEP).ceil().max(1.0) as usize;
        for i in 0..n {
            let t = i as f64 / n as f64;
            let here = At {
                x: ax + (bx - ax) * t,
                y: ay + (by - ay) * t,
                along: along + len * t,
            };
            let (cx, cy) = (cell(here.x), cell(here.y));
            let again =
                |p: &At| here.along - p.along > LAG && (here.x - p.x).hypot(here.y - p.y) <= NEAR;
            if (-1..=1)
                .flat_map(|i| (-1..=1).map(move |j| (cx + i, cy + j)))
                .any(|c| seen.get(&c).is_some_and(|ps| ps.iter().any(again)))
            {
                twice += len / n as f64;
            }
            seen.entry((cx, cy)).or_default().push(here);
        }
        along += len;
    }
    twice
}

fn score(route: &Route) -> Score {
    let track = route
        .track()
        .unwrap_or_else(|e| panic!("{}: the track must answer: {e:#}", route.key));
    let how = match (&track.geom, track.ride) {
        (None, _) => How::None,
        (Some(_), Some(_)) => How::Matched,
        (Some(_), None) => How::Snapped,
    };
    let geom = track.geom.unwrap_or_default();
    let path: Vec<(f64, f64)> = geom
        .iter()
        .filter_map(|p| Some((p.get("lat")?.as_f64()?, p.get("lon")?.as_f64()?)))
        .collect();
    let round = |x: f64, to: f64| (x * to).round() / to;
    Score {
        how,
        refused: track.refused,
        km: round(length_and_longest_km(&geom).0, 1000.0),
        twice_m: twice_m(&path).round(),
        off_median_m: round(
            median_distance_m(&geom, &route.fixes()).unwrap_or(0.0),
            10.0,
        ),
        short_m: route
            .short_of_m(&geom)
            .map(|(board, alight)| (board.round(), alight.round())),
    }
}

/// How far (m) from both its stations a ride's fixes begin and end when cut.
const CUT_M: f64 = 400.0;
/// The longest route (km) whose rides are cut: a longer one is minutes more of
/// the same search.
const CUT_KM: f64 = 50.0;

/// How near (m) both its stations a whole track must come for its cut one to be
/// held to them: a label can name a station its line does not call at.
const AT_STATION_M: f64 = 100.0;

/// What is wrong with the route's track once every ride's fixes begin and end
/// [`CUT_M`] from its stations: it must still run from the one to the other.
/// Nothing, where that leaves no ride with enough fixes to match.
fn cut_short(mut route: Route, whole: &Score) -> Vec<String> {
    let Some((board, alight)) = stations_of(&route.key) else {
        return Vec::new();
    };
    let reaches = whole.short_m.is_some_and(|(b, a)| b.max(a) <= AT_STATION_M);
    if whole.how != How::Matched || whole.km > CUT_KM || !reaches {
        return Vec::new();
    }
    let near = |name: &str, lat: f64, lon: f64| {
        route
            .from_station_m(name, (lat, lon))
            .is_some_and(|d| d < CUT_M)
    };
    let rides = route
        .rides
        .iter()
        .map(|r| {
            let from = r.iter().take_while(|f| near(board, f.lat, f.lon)).count();
            let rest = &r[from..];
            let to = rest
                .iter()
                .rev()
                .take_while(|f| near(alight, f.lat, f.lon))
                .count();
            rest[..rest.len() - to].to_vec()
        })
        .collect();
    route.rides = rides;
    let cut = score(&route);
    if cut.how != How::Matched {
        return Vec::new();
    }
    let mut out = Vec::new();
    if let (Some(was), Some(now)) = (whole.short_m, cut.short_m)
        && (now.0 > was.0 + 50.0 || now.1 > was.1 + 50.0)
    {
        out.push(format!(
            "its rides cut short, its track begins {} m and ends {} m from its stations",
            now.0, now.1
        ));
    }
    if (cut.km - whole.km).abs() > 0.02 * whole.km {
        out.push(format!(
            "its rides cut short, its track is {} km long, not {}",
            cut.km, whole.km
        ));
    }
    out
}

/// What got worse, each beyond what re-reading the same rails could move it.
fn regressions(was: &Score, now: &Score) -> Vec<String> {
    let mut out = Vec::new();
    if now.how < was.how {
        let why = now.refused.join("; ");
        out.push(format!("{:?} -> {:?} ({why})", was.how, now.how));
        return out;
    }
    // A route that had no track has nothing its new one could be worse than.
    if was.how == How::None {
        return out;
    }
    if now.twice_m > was.twice_m + 20.0 {
        out.push(format!("run twice {} -> {} m", was.twice_m, now.twice_m));
    }
    if now.off_median_m > was.off_median_m + 5.0 {
        out.push(format!(
            "fixes off it {} -> {} m",
            was.off_median_m, now.off_median_m
        ));
    }
    if (now.km - was.km).abs() > 0.01 * was.km {
        out.push(format!("length {} -> {} km", was.km, now.km));
    }
    let ends = |s: &Score| {
        s.short_m
            .map_or([0.0; 2], |(board, alight)| [board, alight])
    };
    for (which, (was, now)) in ["first", "last"]
        .iter()
        .zip(ends(was).iter().zip(ends(now)))
    {
        if now > was + 20.0 {
            out.push(format!("{was} -> {now} m from its {which} station"));
        }
    }
    out
}

#[test]
fn every_golden_route_keeps_its_track() {
    if !Path::new(GOLDEN).is_dir() {
        eprintln!("SKIPPED: no rail corpus at {GOLDEN}; see this file's header.");
        return;
    }
    let mut files: Vec<_> = std::fs::read_dir(GOLDEN)
        .expect("the rail corpus is readable")
        .map(|e| e.expect("a directory entry").path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .collect();
    assert!(!files.is_empty(), "the rail corpus is empty");
    // Largest first, so the long routes do not finish alone at the end.
    files.sort_by_key(|p| std::cmp::Reverse(p.metadata().map_or(0, |m| m.len())));

    let queue = Mutex::new(files.into_iter());
    let scores: Mutex<BTreeMap<String, Score>> = Mutex::new(BTreeMap::new());
    let failures: Mutex<Vec<String>> = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for _ in 0..WORKERS {
            s.spawn(|| {
                loop {
                    let Some(file) = queue.lock().expect("the queue").next() else {
                        return;
                    };
                    let text = std::fs::read(&file).expect("a route file is readable");
                    let json = serde_json::from_slice(&text).expect("a route file parses");
                    let route = Route::from_json(&json).expect("a route file is a route");
                    let score = score(&route);
                    // The decoder's placeholder is many journeys: a track under
                    // it would be drawn for rides it never was.
                    assert!(
                        route.key.contains('→') || score.how == How::None,
                        "{} names no journey and has a track",
                        route.key
                    );
                    let key = route.key.clone();
                    let wrong = cut_short(route, &score);
                    failures
                        .lock()
                        .expect("the failures")
                        .extend(wrong.iter().map(|w| format!("{key}: {w}")));
                    scores.lock().expect("the scores").insert(key, score);
                }
            });
        }
    });
    let scores = scores.into_inner().expect("the scores");
    let mut failures = failures.into_inner().expect("the failures");

    if std::env::var("RAIL_BLESS").is_ok() {
        let text = serde_json::to_string_pretty(&scores).expect("the scores serialise");
        std::fs::write(BASELINE, text + "\n").expect("the baseline is writable");
        eprintln!(
            "rail: BLESSED {} route(s) into rail-baseline.json",
            scores.len()
        );
        return;
    }

    let floor: BTreeMap<String, Score> = serde_json::from_str(
        &std::fs::read_to_string(BASELINE).expect("a rail corpus has a baseline: RAIL_BLESS=1"),
    )
    .expect("the baseline parses");
    for (key, now) in &scores {
        match floor.get(key) {
            None => failures.push(format!("{key}: no floor: RAIL_BLESS=1")),
            Some(was) => {
                for r in regressions(was, now) {
                    failures.push(format!("{key}: {r}"));
                }
            }
        }
    }
    for key in floor.keys().filter(|k| !scores.contains_key(*k)) {
        failures.push(format!(
            "{key}: in the baseline and not in the corpus: RAIL_BLESS=1"
        ));
    }
    let of = |h: How| scores.values().filter(|s| s.how == h).count();
    eprintln!(
        "rail: {} route(s): {} matched, {} snapped, {} without a track; {:.0} m run twice",
        scores.len(),
        of(How::Matched),
        of(How::Snapped),
        of(How::None),
        scores.values().map(|s| s.twice_m).sum::<f64>()
    );
    assert!(
        failures.is_empty(),
        "rail: {} regression(s)\n  {}",
        failures.len(),
        failures.join("\n  ")
    );
}

#[test]
fn a_track_run_back_over_itself_is_counted() {
    // 1 km north, 400 m back, and on to 2 km: 800 m are covered again.
    let at = |m: f64| (51.5 + m / 110_574.0, -0.1);
    let once = [at(0.0), at(1000.0), at(2000.0)];
    let back = [at(0.0), at(1000.0), at(600.0), at(2000.0)];
    assert_eq!(twice_m(&once), 0.0);
    assert!(
        (twice_m(&back) - 800.0).abs() < 80.0,
        "{} m",
        twice_m(&back)
    );
}
