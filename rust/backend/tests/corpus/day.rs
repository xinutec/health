//! A whole day with no database, against the last blessed timeline:
//!
//! ```text
//!   fixture.inputs → head::capture → build_day_request → fold → states
//! ```
//!
//! It starts at `fixture.inputs`, so nothing that produces an input
//! (`classification_inputs::load`, every query and join in it) runs here or
//! anywhere in the corpus: a loader change can be green while moving the answer.
//!
//! The oracle, `expected.statesOut`, is this pipeline's last blessed output: it
//! catches a regression, not "always wrong" (the narratives grade correctness).
//! `DAY_BLESS=1` rewrites it per fixture, so it is safe sharded but complete only
//! with both shards; bless on a clean tree and read the golden repo's diff.
//! Local-only: `tests/golden/days` is gitignored, and the runner announces a
//! skip.

use std::collections::BTreeMap;

use serde_json::{Map, Value, json};

use super::Replay;

/// Days whose timeline diverges from the blessed oracle, each adjudicated.
///
/// ⚠ This list may only shrink. Listing a day keeps the other days checkable
/// instead of one red day hiding them all; re-capturing a day to make a miss
/// go away is forbidden.
const KNOWN_DIVERGENT: [&str; 0] = [];

/// The tables an unanswered key may belong to; anything else is a new gap.
/// `nearbyWays`, `nearbyStations` and `linesAtPoint` count for days that leave
/// the mirror's ground (the Eurostar, Paris to San Sebastián), which declines at
/// capture and on the pod alike; every other day's ceiling still holds.
const UNANSWERED_KINDS: [&str; 6] = [
    "reverseGeocode",
    "nearbyLandmarks",
    "transitStops",
    "nearbyWays",
    "nearbyStations",
    "linesAtPoint",
];

/// Keys the offline answerer cannot supply, per day, beyond the blank-zone
/// `bestPlace` asked before `tzAt` resolves: a ceiling that must fall, not a
/// budget. It holds the two tables declined on purpose, `reverseGeocode` (a
/// Nominatim call on derived coordinates) and `transitStops` (injected). Per day,
/// so a shard can check it and it says which day grew. A change moving stays
/// or walks derives new `reverseGeocode` keys and moves this table in the same
/// commit; `DAY_UNANSWERED_OUT=<path>` prints what a run measured.
const UNANSWERED_BY_DAY: [(&str, usize); 59] = [
    ("2026-04-29", 8),
    ("2026-04-30", 6),
    ("2026-05-11", 2),
    ("2026-05-12", 3),
    ("2026-05-14", 1),
    ("2026-05-15", 2),
    ("2026-05-18", 3),
    ("2026-05-20", 3),
    ("2026-05-22", 5),
    ("2026-05-25", 5),
    ("2026-06-02", 3),
    ("2026-06-09", 6),
    ("2026-06-12", 5),
    ("2026-06-15", 9),
    ("2026-06-16", 5), // +1: the pharmacy stop the walkDwell fix carves asks its own naming geocode
    ("2026-06-17", 2),
    ("2026-06-18", 6),
    ("2026-06-22", 2),
    ("2026-06-23", 3),
    ("2026-06-24", 4),
    ("2026-06-28", 2),
    ("2026-06-29", 2),
    ("2026-07-01", 3),
    ("2026-07-02", 2),
    ("2026-07-06", 2),
    ("2026-07-07", 1),
    ("2026-07-10", 3),
    ("2026-07-12", 2),
    ("2026-07-14", 2),
    ("2026-07-15", 1),
    ("2026-07-16", 3),
    ("2026-07-17", 7),
    ("2026-07-30", 2),
    ("2026-08-05", 2),
    ("2026-08-06", 2),
    ("2026-08-07", 3),
    ("2026-08-08", 10),
    ("2026-08-09", 2),
    ("2026-08-13", 3),
    ("2026-09-06", 5),
    ("2026-09-15", 3),
    // Captured the same day, mid-journey: 9 geocodes and 3 ways off the
    // mirror's ground in France and under the Channel.
    ("2026-10-01", 202),
    // Under the decoder's head a stay asks a geocode the mirror itself has no
    // answer for (`recapture-asks` answered every other key).
    ("2026-10-07", 1),
    ("2026-10-08", 1),
    // Platform waits, and the walks to them, end at spots the recordings never asked.
    ("2026-05-10", 1),
    ("2026-05-16", 1),
    ("2026-05-17", 1),
    ("2026-07-19", 1),
    ("2026-07-31", 2),
    ("2026-08-10", 1),
    ("2026-08-11", 1),
    ("2026-08-25", 1),
    ("2026-09-27", 4),
    ("2026-10-11", 4),
    ("2026-10-20", 1),
    ("2026-10-25", 2),
    ("2026-10-27", 2),
    ("2026-11-01", 1),
    ("2026-11-03", 1),
];

fn ceiling_for(date: &str) -> usize {
    UNANSWERED_BY_DAY
        .iter()
        .find(|(d, _)| *d == date)
        .map_or(0, |(_, n)| *n)
}

/// `null` and absent are the same state here: older fixtures drop absent
/// fields where Lean writes `null`. Dropping nulls on both sides equates exactly
/// those; a field one side fills still differs.
fn drop_nulls(v: &Value) -> Value {
    match v {
        Value::Object(o) => Value::Object(
            o.iter()
                .filter(|(_, v)| !v.is_null())
                .map(|(k, v)| (k.clone(), drop_nulls(v)))
                .collect::<Map<String, Value>>(),
        ),
        Value::Array(a) => Value::Array(a.iter().map(drop_nulls).collect()),
        other => other.clone(),
    }
}

pub struct Day {
    golden: &'static str,
    /// Injection makes the run report-only: the oracle was not blessed under
    /// these priors, so a mismatch is the measurement. It covers the stays no
    /// narrative row grades.
    report_only: bool,
    places: BTreeMap<String, Vec<Value>>,
    measured: BTreeMap<String, usize>,
    failures: Vec<String>,
    unanswered: Vec<String>,
    divergent: Vec<String>,
    agreed: usize,
    graded: usize,
    asks: usize,
}

impl Day {
    pub fn new(golden: &'static str, report_only: bool) -> Self {
        Self {
            golden,
            report_only,
            places: BTreeMap::new(),
            measured: BTreeMap::new(),
            failures: Vec::new(),
            unanswered: Vec::new(),
            divergent: Vec::new(),
            agreed: 0,
            graded: 0,
            asks: 0,
        }
    }

    pub fn grade(&mut self, name: &str, rep: &Replay) {
        let date = &name[..10];
        self.graded += 1;
        let fx = &rep.fx;

        // Every oracle here catches a regression, none "always wrong": red means
        // the answer moved, not that it got worse.
        let Some(want) = fx.pointer("/expected/statesOut").cloned() else {
            self.failures.push(format!(
                "{name}: no `expected.statesOut` to replay against. A fixture \
                 written by `--example capture_trace` carries one; an older day \
                 that lost it cannot be regraded without a re-capture."
            ));
            return;
        };
        self.asks = self.asks.max(rep.asks.len());

        // The only accepted residue: the blank-zone `bestPlace` asked before
        // `tzAt` resolves, declined. Anything else unanswered means the timeline
        // came from a default, and matching `statesOut` would be luck.
        let mut n = 0usize;
        for m in &rep.declined() {
            if m.what == "bestPlace" && m.key.ends_with('|') {
                continue;
            }
            // The three matcher reads are asks too; a missing one draws the leg
            // raw, as the blessed timeline did, and the walk gate bounds them.
            if backend::fold::OSM_READS.contains(&m.what.as_str()) {
                continue;
            }
            if UNANSWERED_KINDS.contains(&m.what.as_str()) {
                n += 1;
                self.unanswered
                    .push(format!("{name}: {}({})", m.what, m.key));
            } else {
                self.failures
                    .push(format!("{name}: unanswered {}({})", m.what, m.key));
            }
        }
        self.measured.insert(date.to_string(), n);
        let ceiling = ceiling_for(date);
        if n > ceiling {
            self.failures.push(format!(
                "{name}: {n} key(s) unanswered, up from the {ceiling} measured for this day — \
                 each is a lookup the recorded trace never answered, so the day was built from \
                 a default for it (#1076)"
            ));
        }

        let got = rep.out.get("states").cloned().unwrap_or(Value::Null);

        // Every stay's place, positionally: a ts-keyed diff lies, because 06-22
        // carries two rows with the same `startTs`.
        if self.report_only || std::env::var("VENUE_PLACES_OUT").is_ok() {
            let rows: Vec<Value> = got
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_default()
                .iter()
                .filter(|st| st.get("mode").and_then(Value::as_str) == Some("stationary"))
                .map(|st| {
                    json!({
                        "startTs": st.get("startTs").cloned().unwrap_or(Value::Null),
                        "endTs": st.get("endTs").cloned().unwrap_or(Value::Null),
                        "place": st.get("place").cloned().unwrap_or(Value::Null),
                    })
                })
                .collect();
            self.places.insert(name.to_string(), rows);
        }
        if self.report_only {
            self.agreed += 1;
            return;
        }
        let same = drop_nulls(&got) == drop_nulls(&want);
        if !same && std::env::var("DAY_BLESS").is_ok() {
            let mut fx2 = fx.clone();
            *fx2.pointer_mut("/expected/statesOut")
                .expect("the oracle node exists — we just read it") = got.clone();
            std::fs::write(format!("{}/{name}", self.golden), fx2.to_string())
                .unwrap_or_else(|e| panic!("blessing {name}: {e}"));
            eprintln!("  BLESSED  {name}: statesOut rewritten from the Lean arm");
            self.agreed += 1;
            return;
        }
        match (same, KNOWN_DIVERGENT.contains(&name)) {
            (true, false) => self.agreed += 1,
            (false, true) => self
                .divergent
                .push(format!("{name}: {}", first_state_difference(&got, &want))),
            (false, false) => self
                .failures
                .push(format!("{name}: {}", first_state_difference(&got, &want))),
            // A day that agrees while listed as divergent is not a pass. It
            // means the divergence is gone and the list is now a lie, and a
            // stale entry here would hide the next real one.
            (true, true) => self.failures.push(format!(
                "{name} is listed as divergent on #1054 but now agrees — delete the entry"
            )),
        }
    }

    pub fn finish(self) -> Vec<String> {
        if let Ok(out) = std::env::var("VENUE_PLACES_OUT") {
            std::fs::write(
                &out,
                serde_json::to_string_pretty(&self.places).expect("the place dump serialises"),
            )
            .expect("writing VENUE_PLACES_OUT");
            eprintln!("day: {} day(s) of stay places -> {out}", self.places.len());
        }
        // The table this run measured, for re-blessing `UNANSWERED_BY_DAY`.
        // Appends: the two shards each write their own half.
        if let Ok(out) = std::env::var("DAY_UNANSWERED_OUT") {
            let lines: String = self
                .measured
                .iter()
                .filter(|(_, n)| **n > 0)
                .map(|(d, n)| format!("    (\"{d}\", {n}),\n"))
                .collect();
            use std::io::Write;
            let mut f = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&out)
                .expect("DAY_UNANSWERED_OUT is writable");
            f.write_all(lines.as_bytes()).expect("writing the table");
        }
        if self.report_only {
            eprintln!(
                "day: REPORT-ONLY — replayed under $VENUE_PRIORS_FILE, so the oracle is not \
                 enforced against an arm nobody blessed. Diff two arms' $VENUE_PLACES_OUT files."
            );
            return Vec::new();
        }

        for d in &self.divergent {
            eprintln!("  #1054     {d}");
        }
        for u in &self.unanswered {
            eprintln!("  unanswered {u}");
        }
        let mut out = Vec::new();
        if !self.failures.is_empty() {
            out.push(format!(
                "day: {}/{} days replay to the blessed timeline (most asks in a day: {}).\n{}",
                self.agreed,
                self.graded,
                self.asks,
                self.failures.join("\n")
            ));
            return out;
        }
        if self.agreed + self.divergent.len() != self.graded {
            out.push(
                "day: some day neither agreed nor diverged, which means it was skipped".to_string(),
            );
            return out;
        }
        eprintln!(
            "day: {}/{} days replay to the blessed timeline; {} known-divergent (#1054); \
             {} key(s) declined; most asks in a day: {}",
            self.agreed,
            self.graded,
            self.divergent.len(),
            self.unanswered.len(),
            self.asks
        );
        out
    }
}

fn lat_lon(v: &Value) -> Option<(f64, f64)> {
    match v.as_array()?.as_slice() {
        [a, b] => Some((a.as_f64()?, b.as_f64()?)),
        _ => None,
    }
}

/// Great-circle metres between two positions.
fn metres(p: (f64, f64), q: (f64, f64)) -> f64 {
    let (la1, lo1, la2, lo2) = (
        p.0.to_radians(),
        p.1.to_radians(),
        q.0.to_radians(),
        q.1.to_radians(),
    );
    let h = ((la2 - la1) / 2.0).sin().powi(2)
        + la1.cos() * la2.cos() * ((lo2 - lo1) / 2.0).sin().powi(2);
    2.0 * 6_371_008.8 * h.sqrt().asin()
}

/// The first state that differs, and which of its fields.
fn first_state_difference(got: &Value, want: &Value) -> String {
    let empty = Vec::new();
    let g = got.as_array().unwrap_or(&empty);
    let w = want.as_array().unwrap_or(&empty);
    for i in 0..g.len().max(w.len()) {
        let (a, b) = (g.get(i).map(drop_nulls), w.get(i).map(drop_nulls));
        if a == b {
            continue;
        }
        let (Some(a), Some(b)) = (&a, &b) else {
            return format!(
                "{} states vs {} — state {i} exists on only one side",
                g.len(),
                w.len()
            );
        };
        let keys: std::collections::BTreeSet<&String> = a
            .as_object()
            .into_iter()
            .chain(b.as_object())
            .flat_map(serde_json::Map::keys)
            .collect();
        let fields: Vec<String> = keys
            .into_iter()
            .filter(|k| a.get(k.as_str()) != b.get(k.as_str()))
            .map(|k| {
                let (x, y) = (
                    a.get(k.as_str()).unwrap_or(&Value::Null),
                    b.get(k.as_str()).unwrap_or(&Value::Null),
                );
                // A position is where he was: the log says how far it moved,
                // never where.
                if k == "placeAt" {
                    return match (lat_lon(x), lat_lon(y)) {
                        (Some(p), Some(q)) => format!("{k}: moved {:.1} m", metres(p, q)),
                        (Some(_), None) => format!("{k}: now set vs blessed null"),
                        (None, Some(_)) => format!("{k}: now null vs blessed set"),
                        (None, None) => format!("{k}: differs"),
                    };
                }
                format!("{k}: now {x} vs blessed {y}")
            })
            .collect();
        return format!(
            "{} states vs {} — state {i} differs on {}",
            g.len(),
            w.len(),
            fields.join(", ")
        );
    }
    format!("{} states vs {} — no field differs", g.len(), w.len())
}
