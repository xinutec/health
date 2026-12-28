//! One replay of one golden day, shared by every corpus grader: `corpus_gate`
//! replays once per day and hands the result to `day_corpus`, `truth_corpus`,
//! `journey_corpus` and `walk_gate`, so the walk matcher runs once.

use serde_json::Value;

use backend::osm_trace::{Sections, TraceAnswerer};
use backend::rowset_answerer::RowSetAnswerer;

pub mod day;
pub mod feasibility;
pub mod journey;
pub mod page;
pub mod truth;
pub mod walk;

/// One day, replayed once: the fixture as it was fed in, and what the fold said.
/// Graders read different fields, hence `dead_code`.
// dev-lint: allow-keep-allow `corpus` is compiled into several test binaries, and dead_code fires in some and not others
#[allow(dead_code, reason = "the graders use different subsets (doc above)")]
pub struct Replay {
    /// The fixture as the fold read it.
    pub fx: Value,
    /// The fold's reply, parsed.
    pub out: Value,
    /// The day request the fold was driven with; `walk` reads raw fixes out of it.
    pub request: Value,
    /// Every ask the fold made, with whether it was answered. `day` names the
    /// declined ones; `walk` counts the three matcher reads.
    pub asks: Vec<(backend::lean::Ask, bool)>,
}

impl Replay {
    pub fn declined(&self) -> Vec<backend::lean::Ask> {
        self.asks
            .iter()
            .filter(|(_, ok)| !ok)
            .map(|(a, _)| a.clone())
            .collect()
    }

    /// `(answered, declined)` over `walkableRoads`, `buildingsNear`,
    /// `drivableRoads`.
    pub fn osm_counts(&self) -> (u64, u64) {
        backend::fold::OSM_READS.iter().fold((0, 0), |(h, m), w| {
            self.asks
                .iter()
                .filter(|(a, _)| a.what == *w)
                .fold(
                    (h, m),
                    |(h, m), (_, ok)| if *ok { (h + 1, m) } else { (h, m + 1) },
                )
        })
    }
}

/// Every golden day, sorted. `CORPUS_DAYS` is applied by `restrict`, so an empty
/// corpus and a mistyped filter give different messages.
pub fn day_names(golden: &str) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(golden)
        .expect("the corpus directory is readable")
        .filter_map(Result::ok)
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.ends_with(".json"))
        .collect();
    names.sort();
    names
}

/// Narrow the corpus to a comma-separated list of date prefixes, saying so: a
/// subset run is not a gating run. A filter matching nothing fails, or a clean
/// run over nothing would read like a clean run over everything.
pub fn restrict(names: Vec<String>, filter: Option<String>) -> Vec<String> {
    let Some(only) = filter else { return names };
    let want: Vec<&str> = only
        .split(',')
        .map(str::trim)
        .filter(|d| !d.is_empty())
        .collect();
    let kept: Vec<String> = names
        .into_iter()
        .filter(|n| want.iter().any(|d| n.starts_with(d)))
        .collect();
    assert!(
        !kept.is_empty(),
        "CORPUS_DAYS={only:?} matched no fixture — a typo here reads as a clean run over nothing"
    );
    eprintln!(
        "corpus: CORPUS_DAYS restricts this run to {} day(s) — NOT a gating verdict",
        kept.len()
    );
    kept
}

/// The `shard`-th of `of` slices, by index modulo — so each shard draws days
/// from across the corpus rather than one contiguous month, and a slow stretch
/// does not land entirely on one of them.
pub fn shard_of(names: &[String], shard: usize, of: usize) -> Vec<String> {
    names
        .iter()
        .enumerate()
        .filter(|(i, _)| i % of == shard)
        .map(|(_, n)| n.clone())
        .collect()
}

/// Read and parse one fixture.
pub fn read_fixture(golden: &str, name: &str) -> Result<Value, String> {
    let text = std::fs::read_to_string(format!("{golden}/{name}"))
        .map_err(|e| format!("{name}: reading: {e}"))?;
    serde_json::from_str(&text).map_err(|e| format!("{name}: parsing: {e}"))
}

/// Index the day's recorded walkable roads, buildings and drivable ways, so the
/// walk pass runs as in production. Without a trace the matcher's asks are
/// declined and each leg keeps its raw drawing, indistinguishable from a leg
/// left alone. Sections can be present and empty, so entries are counted.
///
/// `Ok(None)`: no walk read captured; the caller records walks as unmeasured.
pub fn load_trace(
    golden: &str,
    name: &str,
    fx: &Value,
    walkable: bool,
    buildings: bool,
    drivable: bool,
) -> Result<Option<TraceAnswerer>, String> {
    // Refuse a fixture captured under different margin or candidate-limit
    // constants: they apply after the ask key, so a change would leave the
    // gate green while the served day differs. An absent stamp passes.
    backend::osm_trace::check_capture_inputs(&fx["meta"]).map_err(|e| format!("{name}: {e}"))?;

    let trace = TraceAnswerer::from_fixture(
        fx,
        &format!("{golden}/{name}"),
        Sections {
            walkable,
            buildings,
            drivable,
        },
    )
    .map_err(|e| format!("{name}: osm trace: {e}"))?;
    // An empty building answer is unmeasured, and the referee knows that per
    // leg (`WalkIn.buildingsMeasured`), so a partial capture is used, and
    // `walks:` names each unmeasured leg.
    Ok(trace.has_walk_capture().then_some(trace))
}

/// Replay one already-parsed fixture. `Err` carries a message already prefixed
/// with `name`, which is the shape every caller's `failures` vector wants.
pub fn replay(name: &str, mut fx: Value, trace: Option<&TraceAnswerer>) -> Result<Replay, String> {
    let (date, user) = (&name[..10], name[11..].trim_end_matches(".json"));

    // The stored decode is the frozen twin's blessed one, as the DB holds it;
    // the fixture's own came from a replaced decoder. A day without a twin is
    // refused: capture it (`decode-day --dry-run` under `DECODE_CAPTURE`).
    let stored = backend::decode_fixture::stored_decode(date, user)
        .map_err(|e| format!("{name}: {e:#}"))?
        .ok_or_else(|| format!("{name}: no frozen decode twin in tests/golden/decoded_days"))?;
    fx["inputs"]["hsmmDecode"] = stored;
    // An instrument's switch: each walk's line after every drawing stage, with
    // its walls, written beside the day (`WalkAnnotate.Flags.stages`).
    let stages_out = std::env::var("WALK_STAGES_OUT").ok();
    if stages_out.is_some() {
        fx["inputs"]["walkStages"] = Value::Bool(true);
    }
    let inputs = &fx["inputs"];
    let rowset = inputs
        .get("osmRowSet")
        .ok_or_else(|| format!("{name}: no osmRowSet to answer from"))?;
    let cap =
        backend::head::capture(inputs, date, user).map_err(|e| format!("{name}: head: {e:#}"))?;
    let rows = RowSetAnswerer::new(rowset).map_err(|e| format!("{name}: row set: {e:#}"))?;

    // The trace first, the row set for what it lacks. Without a trace the
    // answerer tables still come from the fixture; only the matcher reads go.
    let r = match trace {
        Some(t) => backend::fold::run_day(&cap, inputs, &mut backend::lean::Chain(t, rows)),
        None => {
            let tables = TraceAnswerer::from_fixture(
                &fx,
                name,
                Sections {
                    walkable: false,
                    buildings: false,
                    drivable: false,
                },
            )
            .map_err(|e| format!("{name}: osm trace: {e}"))?;
            backend::fold::run_day(&cap, inputs, &mut backend::lean::Chain(tables, rows))
        }
    }
    .map_err(|e| format!("{name}: fold: {e:#}"))?;
    let out: Value =
        serde_json::from_str(&r.out).map_err(|e| format!("{name}: the fold reply: {e}"))?;
    if let Some(dir) = stages_out {
        let walks: Vec<&Value> = out["segs"]
            .as_array()
            .map(|s| s.iter().filter(|g| g.get("walkStages").is_some()).collect())
            .unwrap_or_default();
        std::fs::write(
            format!("{dir}/{name}"),
            serde_json::to_string(&walks).map_err(|e| format!("{name}: stages: {e}"))?,
        )
        .map_err(|e| format!("{name}: WALK_STAGES_OUT is a writable directory: {e}"))?;
    }
    Ok(Replay {
        fx,
        out,
        request: r.request,
        asks: r.asks,
    })
}
