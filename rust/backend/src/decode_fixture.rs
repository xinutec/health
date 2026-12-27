//! The frozen decode corpus, read back into the request `assemblesegments`
//! takes.
//!
//! ```text
//!   tests/golden/decoded_days/<date>-<user>.json ── request ──┬── hsmm_decode_corpus (exact)
//!                                                             └── decode-bench (timed)
//! ```
//!
//! One builder for the gate and the bench, so the bench times the gated
//! request. Fields come from the fixture as `cli::decode::decode_one` builds
//! them from the DB (same cleaners, wire shapes, per-fixture `decodeFlags`);
//! the captured row sets are already boxed.
//!
//! ⚠ The corpus is gitignored real location data: print no coordinate.

use std::path::PathBuf;

use anyhow::{Context, Result};
use serde_json::{Value, json};

/// Where the corpus lives, relative to this crate.
pub fn corpus_dir() -> PathBuf {
    PathBuf::from(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tests/golden/decoded_days"
    ))
}

/// The fixture file names, sorted; `None` when the corpus is not checked out.
pub fn fixture_names() -> Result<Option<Vec<String>>> {
    let dir = corpus_dir();
    if !dir.is_dir() {
        return Ok(None);
    }
    let mut names: Vec<String> = std::fs::read_dir(&dir)
        .with_context(|| format!("reading {}", dir.display()))?
        .filter_map(Result::ok)
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.ends_with(".json"))
        .collect();
    names.sort();
    Ok(Some(names))
}

/// The frozen decode's blessed `expected` for `date` at this
/// `CLASSIFIER_VERSION`, as `save_decode` writes it. A day fixture's own
/// `hsmmDecode` came from a replaced decoder, so replays read this, as
/// production reads the re-decoded row. `Ok(None)` without a frozen twin; an
/// error when it is unblessed.
pub fn stored_decode(date: &str, user: &str) -> Result<Option<Value>> {
    let name = format!("{date}-{user}.json");
    let path = corpus_dir().join(&name);
    let Ok(raw) = std::fs::read_to_string(&path) else {
        return Ok(None);
    };
    let fx: Value = serde_json::from_str(&raw).with_context(|| format!("{name} is not JSON"))?;
    let expected = fx["expected"]
        .as_array()
        .with_context(|| format!("{name}: no expected"))?;
    anyhow::ensure!(
        !expected.is_empty(),
        "{name}: the frozen decode is unblessed (DECODE_BLESS=1 fills `expected`)"
    );
    Ok(Some(fx["expected"].clone()))
}

/// One fixture, parsed: a corpus name, or a path (any name with a `/`) to a
/// frozen request outside the corpus, such as a history capture.
pub fn read(name: &str) -> Result<Value> {
    let path = if name.contains('/') {
        PathBuf::from(name)
    } else {
        corpus_dir().join(name)
    };
    let raw =
        std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?;
    serde_json::from_str(&raw).with_context(|| format!("{name} is not JSON"))
}

/// `tags_json` as stored → `[[k, v], …]`, the pair shape the wire reads.
fn tag_pairs(v: Option<&Value>) -> Vec<Value> {
    v.and_then(Value::as_object).map_or_else(Vec::new, |m| {
        m.iter()
            .filter_map(|(k, val)| val.as_str().map(|s| json!([k, s])))
            .collect()
    })
}

/// A numeric arm knob from the environment, or `null` (absent) — see `flags`.
fn arm_knob(var: &str) -> Value {
    std::env::var(var)
        .ok()
        .and_then(|v| v.parse::<f64>().ok())
        .map_or(Value::Null, |f| json!(f))
}

/// `HSMM_TERM_WEIGHTS='{"lineProximity":0.75}'`: per-family term weights on
/// every request (`examples/tune_weights`). `HSMM_FITTED_PRIORS_DIR=<dir>`:
/// `<dir>/<date>.json` from `fit_emissions`, fitted without that day. Both
/// harness-only; `null` when unset, the shipped model.
fn term_weights() -> Result<Value> {
    match std::env::var("HSMM_TERM_WEIGHTS") {
        Ok(j) => Ok(serde_json::from_str(&j).context("HSMM_TERM_WEIGHTS is JSON")?),
        Err(_) => Ok(Value::Null),
    }
}

/// `HSMM_SEG_EMISSION=<file>`: an arm's segment emission
/// (`Verified.Hsmm.SegmentEmission`) in place of the record's, harness-only.
fn seg_emission(date: &str) -> Result<Value> {
    json_file("HSMM_SEG_EMISSION", date)
}

/// The capture-side fixture of the same day (`tests/golden/days`), when present:
/// the raw rows the frozen request was made from, with what it did not keep.
fn capture_fixture(fx: &Value) -> Result<Option<Value>> {
    let (date, user) = (
        fx["meta"]["date"].as_str().context("meta.date")?,
        fx["meta"]["user"].as_str().context("meta.user")?,
    );
    for dir in ["days", "history/days"] {
        let path = format!(
            "{}/../../tests/golden/{dir}/{date}-{user}.json",
            env!("CARGO_MANIFEST_DIR")
        );
        if let Ok(raw) = std::fs::read_to_string(&path) {
            return Ok(Some(serde_json::from_str(&raw)?));
        }
    }
    Ok(None)
}

/// Each place's count of visits by id, from the capture-side fixture of the
/// same day (`knownPlaces.visitCount`); empty when that fixture is absent.
fn visits_by_id(fx: &Value) -> Result<std::collections::HashMap<i64, f64>> {
    let Some(day) = capture_fixture(fx)? else {
        return Ok(std::collections::HashMap::new());
    };
    Ok(day
        .pointer("/inputs/knownPlaces")
        .and_then(Value::as_array)
        .map_or(&[] as &[Value], Vec::as_slice)
        .iter()
        .filter_map(|p| Some((p.get("id")?.as_i64()?, p.get("visitCount")?.as_f64()?)))
        .collect())
}

/// Write `visits` onto every request place whose id the map knows.
fn attach_visits(places: &mut Value, visits: &std::collections::HashMap<i64, f64>) {
    for p in places.as_array_mut().into_iter().flatten() {
        if let Some(v) = p["id"].as_i64().and_then(|id| visits.get(&id)) {
            p["visits"] = json!(v);
        }
    }
}

/// `HSMM_PLACE_SPREAD=<file>`: the miner's places (`refresh-focus-places
/// --places-out`, `[{id, visits, visitSs}]`) set as `visitSpread` on matching
/// request places, as `known_places` carries in production, for fixtures
/// captured before spreads were measured. Others keep the pooled prior.
fn attach_spread(places: &mut Value) -> Result<()> {
    let Ok(path) = std::env::var("HSMM_PLACE_SPREAD") else {
        return Ok(());
    };
    let mined: Value = serde_json::from_str(
        &std::fs::read_to_string(&path).with_context(|| format!("HSMM_PLACE_SPREAD: {path}"))?,
    )?;
    let by_id: std::collections::HashMap<i64, &Value> = mined
        .as_array()
        .map_or(&[] as &[Value], Vec::as_slice)
        .iter()
        .filter_map(|m| Some((m["id"].as_i64()?, m)))
        .collect();
    for p in places.as_array_mut().into_iter().flatten() {
        if let Some(m) = p["id"].as_i64().and_then(|id| by_id.get(&id)) {
            p["visitSpread"] = json!([m["visits"], m["visitSs"]]);
        }
    }
    Ok(())
}

/// What a frozen observation lacks of the day's fixes, from the same day's
/// capture fixture ([`capture_fixture`]): the reported accuracy on every point
/// whose ts a fix has, how the day before ended, and the fixes themselves as the
/// head cleans them (`reported`, as `decode-day` sends them). Untouched without
/// that fixture.
fn attach_fixes(observation: &mut Value, fx: &Value) -> Result<()> {
    let Some(day) = capture_fixture(fx)? else {
        return Ok(());
    };
    let accuracy: std::collections::HashMap<i64, f64> = ["priorEvening", "today", "morning"]
        .iter()
        .flat_map(|k| {
            day.pointer(&format!("/inputs/phonetrack/{k}"))
                .and_then(Value::as_array)
                .map_or(&[] as &[Value], Vec::as_slice)
                .iter()
        })
        .filter_map(|p| Some((p.get("ts")?.as_i64()?, p.get("accuracy")?.as_f64()?)))
        .collect();
    for p in observation["points"].as_array_mut().into_iter().flatten() {
        if let Some(a) = p["ts"].as_i64().and_then(|ts| accuracy.get(&ts)) {
            p["accuracyM"] = json!(a);
        }
    }
    if observation.get("dayBefore").is_none() {
        observation["dayBefore"] = day["inputs"]["dayBefore"].clone();
    }
    if observation.get("reported").is_none() {
        let date = fx["meta"]["date"].as_str().context("meta.date")?;
        let head = crate::head::run(&day["inputs"], date)?;
        observation["reported"] = crate::head::accuracy_rows(&head.display_fixes);
    }
    Ok(())
}

/// The station points a request frozen before it carried them lacks: those of
/// `tests/golden/stations.json` (the mirror's named railway points, as the
/// request spells them) within the graph's own box. Untouched without the file.
fn attach_stops(req: &mut Value) -> Result<()> {
    if req.get("stops").is_some() {
        return Ok(());
    }
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../tests/golden/stations.json"
    );
    let Ok(raw) = std::fs::read_to_string(path) else {
        return Ok(());
    };
    let all: Vec<Value> = serde_json::from_str(&raw).context("stations.json")?;
    let num = |v: &Value| match v {
        Value::String(s) => s.parse::<u64>().ok().map(f64::from_bits),
        v => v.as_f64(),
    };
    let ends: Vec<(f64, f64)> = req["nodes"]
        .as_array()
        .map_or(&[] as &[Value], Vec::as_slice)
        .iter()
        .filter_map(|n| Some((num(&n["lat"])?, num(&n["lon"])?)))
        .collect();
    let span = |xs: &mut dyn Iterator<Item = f64>| {
        xs.fold((f64::INFINITY, f64::NEG_INFINITY), |(a, b), x| {
            (a.min(x), b.max(x))
        })
    };
    let (la0, la1) = span(&mut ends.iter().map(|p| p.0));
    let (lo0, lo1) = span(&mut ends.iter().map(|p| p.1));
    req["stops"] = Value::Array(
        all.into_iter()
            .filter(|s| {
                num(&s["latBits"]).is_some_and(|x| x >= la0 - 0.01 && x <= la1 + 0.01)
                    && num(&s["lonBits"]).is_some_and(|x| x >= lo0 - 0.02 && x <= lo1 + 0.02)
            })
            .collect(),
    );
    Ok(())
}

/// The JSON file the variable `var` names, or `null` when unset (e.g.
/// `HSMM_TRANS_FIT`, a `{src: {dst: p}}` transition fit). A directory holds
/// `<dir>/<date>.json`, each fitted without its own day.
fn json_file(var: &str, date: &str) -> Result<Value> {
    let Ok(path) = std::env::var(var) else {
        return Ok(Value::Null);
    };
    let mut path = std::path::PathBuf::from(path);
    if path.is_dir() {
        path = path.join(format!("{date}.json"));
    }
    Ok(serde_json::from_str(
        &std::fs::read_to_string(&path).with_context(|| format!("{var}: {}", path.display()))?,
    )?)
}

fn fitted_priors(fx: &Value) -> Result<Value> {
    let Ok(dir) = std::env::var("HSMM_FITTED_PRIORS_DIR") else {
        return Ok(Value::Null);
    };
    let date = fx["meta"]["date"].as_str().context("meta.date")?;
    let path = std::path::Path::new(&dir).join(format!("{date}.json"));
    let text =
        std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?;
    Ok(serde_json::from_str(&text)?)
}

/// The `assemblesegments` request the fixture's day was decoded from.
pub fn request(fx: &Value) -> Result<Value> {
    // Format 3 froze the request itself (`decode-day` under `DECODE_CAPTURE`):
    // nothing to rebuild, only the harness's arm knobs to lay on it.
    if fx["meta"]["fixtureFormatVersion"].as_i64() == Some(3) {
        let mut req = fx["request"].clone();
        anyhow::ensure!(req.is_object(), "a format-3 fixture with no request");
        req["flags"]["fittedPriors"] = fitted_priors(fx)?;
        req["flags"]["termWeights"] = term_weights()?;
        req["flags"]["unknownBelow"] = arm_knob("HSMM_UNKNOWN_BELOW");
        if let Ok(v) = std::env::var("HSMM_MAX_D") {
            req["maxD"] = json!(v.parse::<u64>()?);
        }
        let date = fx["meta"]["date"].as_str().context("meta.date")?;
        req["flags"]["segEmission"] = seg_emission(date)?;
        req["flags"]["transFit"] = json_file("HSMM_TRANS_FIT", date)?;
        attach_fixes(&mut req["observation"], fx)?;
        attach_stops(&mut req)?;
        attach_visits(&mut req["places"], &visits_by_id(fx)?);
        attach_spread(&mut req["places"])?;
        req["flags"]["entryCounts"] = json_file("HSMM_ENTRY_COUNTS", date)?;
        if let Some(p) = crate::decoder_params::from_env(date)? {
            crate::decoder_params::apply(&mut req, &p)?;
        }
        return Ok(req);
    }
    let (meta, inputs) = (&fx["meta"], &fx["inputs"]);
    let date = meta["date"].as_str().context("meta.date")?;
    let tz = meta["tz"].as_str().context("meta.tz")?;
    let bounds = crate::timezone::date_bounds_utc(date, Some(tz))?;

    // The day's fixes, cleaned once like the serving path.
    let fixes: Vec<crate::lean::GpsFix> = inputs["points"]
        .as_array()
        .context("inputs.points")?
        .iter()
        .map(|p| {
            Ok(crate::lean::GpsFix {
                ts: p["ts"].as_i64().context("point ts")?,
                lat: p["lat"].as_f64().context("point lat")?,
                lon: p["lon"].as_f64().context("point lon")?,
                speed_kmh: p["speed_kmh"].as_f64().context("point speed_kmh")?,
                accuracy_m: None,
            })
        })
        .collect::<Result<_>>()?;
    let cleaned = crate::lean::drop_gps_outliers(&fixes)?;

    // The route graph, from the captured raw rows.
    let ways: Vec<Value> = inputs["rawOsmLines"]
        .as_array()
        .context("inputs.rawOsmLines")?
        .iter()
        .filter_map(|l| {
            let geom: Vec<Value> = crate::mirror_source::parse_linestring_wkt(l["geom"].as_str()?)
                .into_iter()
                .map(|(lat, lon)| {
                    json!([
                        crate::fold_payload::bits(lat),
                        crate::fold_payload::bits(lon)
                    ])
                })
                .collect();
            if geom.len() < 2 {
                return None;
            }
            Some(json!({
                "id": format!("{}:{}", l["osm_type"].as_str()?, l["osm_id"].as_str()?),
                "geometry": geom,
                "name": l.get("name").cloned().unwrap_or(Value::Null),
            }))
        })
        .collect();
    let stops: Vec<Value> = inputs["rawOsmPoints"]
        .as_array()
        .context("inputs.rawOsmPoints")?
        .iter()
        .filter_map(|p| {
            Some(json!({
                "latBits": crate::fold_payload::bits(p["lat"].as_f64()?),
                "lonBits": crate::fold_payload::bits(p["lon"].as_f64()?),
                "name": p.get("name").cloned().unwrap_or(Value::Null),
                "tags": tag_pairs(p.get("tags_json")),
            }))
        })
        .collect();
    let crate::lean::WireGraph { edges, nodes } = crate::lean::build_wire_graph(&ways, &stops)?;

    // Sparse proximity: fixture `[ts, {railDistM, roadDistM, roadMaxKmh?}]` →
    // wire `[ts, road, rail, roadMax]` — the order the parser documents.
    let proximity: Vec<Value> = inputs["proximityByMinute"]
        .as_array()
        .context("inputs.proximityByMinute")?
        .iter()
        .map(|e| {
            let (ts, d) = (&e[0], &e[1]);
            json!([ts, d["roadDistM"], d["railDistM"], d["roadMaxKmh"]])
        })
        .collect();

    // Continuity: object coord + long field name → array coord + wire name.
    let continuity = match &inputs["continuityContext"] {
        Value::Null => Value::Null,
        c => {
            let coord = match c.get("priorPlaceCoord") {
                Some(Value::Object(o)) => {
                    let f = |k: &str| -> Result<f64> {
                        o.get(k)
                            .and_then(|v| {
                                v.as_f64()
                                    .or_else(|| v.as_str().and_then(|s| s.parse().ok()))
                            })
                            .with_context(|| format!("priorPlaceCoord.{k}"))
                    };
                    json!([f("lat")?, f("lon")?])
                }
                _ => Value::Null,
            };
            json!({
                "priorPlaceId": c["priorPlaceId"],
                "priorPlaceCoord": coord,
                "hoursSince": c["hoursSinceLastConfirmedFix"],
                "priorPosterior": c["priorPosterior"],
            })
        }
    };

    let places = inputs["places"]
        .as_array()
        .context("inputs.places")?
        .iter()
        // Captured rows name the columns; the wire names the concepts —
        // the same mapping decode_places does for the serving path.
        .map(|p| {
            json!({
                "id": p["id"], "name": p["displayName"], "lat": p["lat"], "lon": p["lon"],
                "hourProfile": p.get("hourProfile").cloned().unwrap_or(Value::Null),
                "dwell": p["totalDwellSec"],
            })
        })
        .collect::<Vec<_>>();

    let mut req = json!({
        "observation": {
            "startUtc": bounds.start_utc,
            "points": cleaned.iter().map(|p| json!({
                "ts": p.ts, "lat": p.lat, "lon": p.lon, "speedKmh": p.speed_kmh
            })).collect::<Vec<_>>(),
            "hr": inputs["hr"],
            "steps": inputs["steps"],
            "sleep": inputs["sleep"],
            "localCtx": crate::timezone::local_ctx_table(bounds.start_utc, bounds.end_utc, tz)?,
            "proximity": proximity,
        },
        "edges": edges,
        "nodes": nodes,
        "places": places,
        "placeNearLine": inputs["placeNearLine"],
        "railStopRelations": inputs.get("railStopRelations").cloned().unwrap_or(Value::Null),
        "continuity": continuity,
        "flags": {
            // Arm knob, harness-only: absent unless the environment sets
            // it, and production never builds its request here.
            "unknownBelow": arm_knob("HSMM_UNKNOWN_BELOW"),
            "fittedPriors": fitted_priors(fx)?,
            "termWeights": term_weights()?,
            "segEmission": seg_emission(date)?,
            "transFit": json_file("HSMM_TRANS_FIT", date)?,
        },
        "date": date,
        "tz": tz,
    });
    if let Ok(v) = std::env::var("HSMM_MAX_D") {
        req["maxD"] = json!(v.parse::<u64>()?);
    }
    attach_fixes(&mut req["observation"], fx)?;
    attach_stops(&mut req)?;
    attach_visits(&mut req["places"], &visits_by_id(fx)?);
    attach_spread(&mut req["places"])?;
    req["flags"]["entryCounts"] = json_file("HSMM_ENTRY_COUNTS", date)?;
    if let Some(p) = crate::decoder_params::from_env(date)? {
        crate::decoder_params::apply(&mut req, &p)?;
    }
    Ok(req)
}
