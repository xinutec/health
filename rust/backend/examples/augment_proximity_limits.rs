//! Give frozen decode fixtures the road limit their proximity rows predate:
//! the fourth column of `request.observation.proximity`, from the live mirror,
//! in place. Each day's fixes are asked as `decode-day` asks them; a row keeps
//! its frozen distances and gains the limit only where both it and the fresh
//! answer have a road. Reads only: an uncovered coordinate is not queued.
//!
//! ```text
//! scripts/prod-db.sh cargo run --release -p backend --example augment_proximity_limits -- <fixture.json>...
//! ```

use anyhow::{Context, Result};
use serde_json::Value;
use std::collections::HashMap;

/// Give frozen decode fixtures the road limit their proximity rows predate.
#[derive(clap::Parser)]
struct Args {
    /// The fixtures to rewrite in place
    #[arg(required = true)]
    fixtures: Vec<String>,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = <Args as clap::Parser>::parse();
    let cfg = backend::config::DbConfig::from_env().context("reading database configuration")?;
    let pool = backend::db::connect(&cfg.url())
        .await
        .context("connecting to the database")?;
    for path in args.fixtures {
        let mut fx: Value =
            serde_json::from_str(&std::fs::read_to_string(&path).context(path.clone())?)?;
        // Format 3 froze the request; format 2 keeps the inputs it is rebuilt from.
        let frozen = fx["request"].is_object();
        let req = if frozen {
            fx["request"].clone()
        } else {
            backend::decode_fixture::request(&fx)?
        };
        let obs = &req["observation"];
        let start = obs["startUtc"].as_i64().context("observation.startUtc")?;
        let minutes = obs["localCtx"].as_array().map_or(0, Vec::len) as i64;
        let pts: Vec<(i64, f64, f64)> = obs["points"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|p| Some((p["ts"].as_i64()?, p["lat"].as_f64()?, p["lon"].as_f64()?)))
            .collect();
        let plan = backend::lean::proximity_queries(start, start + minutes * 60, &pts)?;
        let queries = plan.queries.clone();
        // Coverage is judged as of the day itself: its boxes are stale by now,
        // and their rows are still the mirror's.
        let now_ms = (start + minutes * 60) * 1000;
        let answers =
            backend::mirror_source::with_mirror_reader(pool.clone(), now_ms, move |ans| {
                let mut out = Vec::with_capacity(queries.len());
                for q in &queries {
                    if let Some(ways) = ans.nearby_ways(q.lat(), q.lon())? {
                        out.push(backend::lean::ProximityAnswer::new(q, ways));
                    }
                }
                Ok(out)
            })
            .await?;
        let (fresh, unanswered) = backend::lean::proximity_table(&plan.minutes, &answers)?;
        // ts -> the fresh row's limit, where the fresh row has a road.
        let limits: HashMap<i64, Value> = fresh
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|r| {
                let r = r.as_array()?;
                (!r.get(1)?.is_null()).then(|| Some((r[0].as_i64()?, r.get(3)?.clone())))?
            })
            .collect();
        let (mut rows, mut with_road, mut limited) = (0, 0, 0);
        let table = if frozen {
            &mut fx["request"]["observation"]["proximity"]
        } else {
            &mut fx["inputs"]["proximityByMinute"]
        };
        for r in table.as_array_mut().into_iter().flatten() {
            let Some(r) = r.as_array_mut() else { continue };
            rows += 1;
            let limit = r[0].as_i64().and_then(|ts| limits.get(&ts)).cloned();
            limited += usize::from(limit.as_ref().is_some_and(|l| !l.is_null()));
            if frozen {
                // `[ts, road, rail, roadMax]`, bit patterns.
                r.truncate(3);
                if r.get(1).is_some_and(|d| !d.is_null()) {
                    with_road += 1;
                    r.extend(limit);
                }
            } else if let Some(d) = r.get_mut(1).and_then(Value::as_object_mut) {
                // `[ts, {railDistM, roadDistM, roadMaxKmh}]`, plain numbers.
                d.remove("roadMaxKmh");
                if d.get("roadDistM").is_some_and(|x| !x.is_null()) {
                    with_road += 1;
                    let kmh = limit
                        .and_then(|l| l.as_str()?.parse::<u64>().ok())
                        .map(f64::from_bits);
                    d.insert("roadMaxKmh".into(), serde_json::json!(kmh));
                }
            }
        }
        let mut buf = Vec::new();
        let fmt = serde_json::ser::PrettyFormatter::with_indent(b"\t");
        let mut ser = serde_json::Serializer::with_formatter(&mut buf, fmt);
        serde::Serialize::serialize(&fx, &mut ser)?;
        buf.push(b'\n');
        std::fs::write(&path, buf).context(path.clone())?;
        eprintln!(
            "{path}: {limited} of {with_road} road rows have a limit ({rows} rows; {unanswered} minute(s) the mirror does not cover)"
        );
    }
    pool.close().await;
    Ok(())
}
