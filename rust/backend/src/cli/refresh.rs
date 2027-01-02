//! The nightly refresh crons: focus places, presence log, rail routes, rail
//! stops, bus routes.

use super::mirror::*;
use anyhow::{Context, Result};
use backend::db;
use backend::mirror_source::Misses;
use backend::routes::velocity::compute;

/// How a run of the miner is measured rather than written: the outputs ride the
/// production mining path, so what they show is what the cron mines.
pub(crate) struct MineSinks {
    /// Mine and report, writing nothing.
    pub(crate) dry: bool,
    /// The places as they would be written, each with its visits.
    pub(crate) places_out: Option<String>,
    /// The blob of his habits as it would be written.
    pub(crate) priors_out: Option<String>,
    /// Mine as the window stood at this instant: a measurement flag, for a dry
    /// run only, since the rows describe now.
    pub(crate) as_of: Option<chrono::DateTime<chrono::Utc>>,
}

/// Relearn `focus_places`, `focus_visits` and `venue_type_priors` from the days as read and the
/// PhoneTrack history under them: the IO around `Verified.Geo.FocusPlaces` (which visits are at
/// one place) and `Verified.Geo.FocusMining.mineCluster` (what each is called).
pub(crate) async fn refresh_focus_places(
    pool: &sqlx::MySqlPool,
    only_user: Option<&str>,
    lookback_days: i64,
    sinks: &MineSinks,
) -> Result<()> {
    if !sinks.dry {
        backend::schema::migrate(pool).await?;
    }

    let users: Vec<String> = match only_user {
        Some(u) => vec![u.to_string()],
        None => sqlx::query_scalar("SELECT user_id FROM nc_tokens")
            .fetch_all(pool)
            .await
            .context("listing users with Nextcloud linked")?,
    };
    if users.is_empty() {
        eprintln!("refresh-focus-places: no users with Nextcloud linked");
        return Ok(());
    }

    for user_id in &users {
        if let Err(e) = refresh_focus_places_one(pool, user_id, lookback_days, sinks).await {
            // One user's failure must neither strand the others nor read as
            // success.
            eprintln!("refresh-focus-places: [{user_id}] FAILED: {e:#}");
            return Err(e);
        }
    }
    Ok(())
}

pub(crate) async fn refresh_focus_places_one(
    pool: &sqlx::MySqlPool,
    user_id: &str,
    lookback_days: i64,
    sinks: &MineSinks,
) -> Result<()> {
    use sqlx::Row as _;

    // `focus_nc_base_url`, not `Config::nextcloud_base_url`, which is None in
    // production (a real state for the sync).
    let nc_base_url = backend::config::focus_nc_base_url();
    let ctx = backend::nextcloud::phonetrack::PhoneTrack::open(
        backend::http::client()?,
        pool,
        &nc_base_url,
        user_id,
    )
    .await
    .with_context(|| format!("opening PhoneTrack for {user_id}"))?;

    // The window's anchor is a parameter: each stay's subtype comes from a
    // cluster built over the whole window, so only anchoring it asks what was
    // knowable on a past day.
    let anchor = sinks.as_of.unwrap_or_else(chrono::Utc::now);
    let window_start = (anchor - chrono::Duration::days(lookback_days)).timestamp();

    // ── 1. his days as read, and the visits known from before them ──────────
    // The first time, every day there is.
    let kept: Vec<backend::lean::Visit> =
        backend::learned_places::visits(pool, user_id, 0, window_start)
            .await?
            .into_iter()
            .map(|(_, v)| v)
            .collect();
    let read = backend::learned_places::stretches(
        pool,
        user_id,
        if kept.is_empty() { 0 } else { window_start },
        anchor.timestamp(),
    )
    .await?;

    // ── 2. the fixes under them ─────────────────────────────────────────────
    let day = |n: i64| -> String {
        (anchor - chrono::Duration::days(n))
            .format("%Y-%m-%d")
            .to_string()
    };
    let mut seen: std::collections::HashSet<(i64, i64, i64)> = std::collections::HashSet::new();
    let micro = |deg: f64| (deg * 1e6).round() as i64;
    let mut points: Vec<(i64, f64, f64, Option<f64>)> = Vec::new();
    let mut failed_devices = 0usize;
    let first = read
        .stops
        .first()
        .map_or(window_start, |s| s.0.min(window_start));
    let mut offset = (anchor.timestamp() - first).div_euclid(86_400) + 1;
    while offset > 0 {
        let start = day(offset);
        let end = day((offset - FOCUS_FETCH_CHUNK_DAYS).max(0));
        // Before the window, only where there is a stop to place.
        let from = (anchor - chrono::Duration::days(offset + 1)).timestamp();
        let to = from + (FOCUS_FETCH_CHUNK_DAYS + 2) * 86_400;
        if to < window_start && !read.stops.iter().any(|s| s.0 < to && from < s.1) {
            offset -= FOCUS_FETCH_CHUNK_DAYS;
            continue;
        }
        let fetched = ctx
            .fetch_range(pool, &start, &end)
            .await
            .with_context(|| format!("fetching PhoneTrack {start}..{end}"))?;
        failed_devices += fetched.failed_devices;
        for p in fetched.points {
            // Chunk bounds are shared, so the same fix arrives twice.
            if seen.insert((p.ts, micro(p.lat), micro(p.lon))) {
                points.push((p.ts, p.lat, p.lon, p.accuracy));
            }
        }
        offset -= FOCUS_FETCH_CHUNK_DAYS;
    }
    points.sort_by_key(|p| p.0);

    // ⚠ Refuse to write on a partial history: the write ends in `DELETE FROM
    // focus_places`, and with a failed device real places match nothing and
    // would be deleted. Skipping a week keeps the previous snapshot.
    if failed_devices > 0 {
        anyhow::bail!(
            "[{user_id}] {failed_devices} PhoneTrack device(s) failed — refusing to rebuild \
             focus_places from a partial history, the previous snapshot stands (#1140)"
        );
    }
    if points.is_empty() {
        eprintln!("[{user_id}] no PhoneTrack history in last {lookback_days}d, skipping");
        return Ok(());
    }
    eprintln!(
        "[{user_id}] {} points under {} stop(s) and {} walk(s), {} visit(s) kept from before",
        points.len(),
        read.stops.len(),
        read.walks.len(),
        kept.len()
    );

    // ── 3. sleep windows, for where he sleeps ───────────────────────────────
    let sleep_rows = sqlx::query(
        "SELECT start_time_utc, end_time_utc FROM sleep WHERE user_id = ? AND is_main_sleep = 1",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await
    .context("reading sleep windows")?;
    let sleep_windows: Vec<[i64; 2]> = sleep_rows
        .iter()
        .map(|r| {
            let s: chrono::NaiveDateTime = r.try_get("start_time_utc")?;
            let e: chrono::NaiveDateTime = r.try_get("end_time_utc")?;
            Ok([s.and_utc().timestamp(), e.and_utc().timestamp()])
        })
        .collect::<Result<Vec<_>>>()?;

    // ── 4. the spots he was at, from Lean ───────────────────────────────────
    let found = backend::lean::focus_spots(&backend::lean::FocusInput {
        points: &points,
        read: &read,
        kept: &kept,
        sleep_windows: &sleep_windows,
        habits_from: window_start,
    })?;
    eprintln!(
        "[{user_id}] {} visit(s) at {} spot(s), {} stay(s) teach his habits",
        found.spots.iter().map(|s| s.visits.len()).sum::<usize>(),
        found.spots.len(),
        found.habit_stays.len()
    );

    // ── 5. what lies near each ──────────────────────────────────────────────
    // `MirrorSource` may only be touched from a blocking thread, inside a
    // closure that cannot await, so zones are resolved first and plain data
    // crosses. Where he sleeps is never looked up, which keeps it, and what
    // kind of place it is, unwritten.
    let zones = backend::tz_lookup::PolygonLookup::new();
    let pending: Vec<Vec<PendingStay>> = std::iter::once(&found.habit_stays)
        .chain(found.spots.iter().filter(|s| !s.private).map(|s| &s.visits))
        .map(|visits| pending_stays(&zones, visits))
        .collect::<Result<_>>()?;
    let now_ms = chrono::Utc::now().timestamp_millis();
    // A dry run asks nothing of the mirror's fetch queue either.
    let misses = if sinks.dry {
        backend::mirror_source::Misses::Forget
    } else {
        backend::mirror_source::Misses::Queue
    };
    let near = backend::mirror_source::with_mirror(pool.clone(), now_ms, misses, move |ans| {
        pending
            .into_iter()
            .map(|stays| {
                let mut found = MinedStays::default();
                for s in stays {
                    // `None` means the mirror could not answer, not "no venues here", so
                    // the stay is left out rather than taken for one on the street.
                    match ans.nearby_landmarks(s.lat, s.lon)? {
                        Some(landmarks) => found.stays.push(s.with(landmarks)),
                        None => found.missed = true,
                    }
                }
                Ok(found)
            })
            .collect::<Result<Vec<_>>>()
    })
    .await?;
    let (habit_stays, near) = near.split_first().context("the habit stays' answers")?;
    let habit_stays = &habit_stays.stays;

    // ── 6. his habits ───────────────────────────────────────────────────────
    // Learned from this window's stays; what earlier runs learned of the days
    // before it stays as it was, so a day long past keeps its name.
    let mut habits = backend::lean::learn_habits(habit_stays)?;
    let learned = habits.len();
    let before = backend::classification_inputs::habit_events(pool, user_id).await?;
    habits.extend(before.into_iter().filter(|e| e.start_unix < window_start));
    eprintln!(
        "[{user_id}] habits: {learned} event(s) from {} stay(s), {} kept from before",
        habit_stays.len(),
        habits.len() - learned
    );

    // ── 7. what each spot is called, and which make up one place ────────────
    let called: Vec<(backend::lean::SpotId, backend::lean::MinedCluster, bool)> = found
        .spots
        .iter()
        .filter(|s| !s.private)
        .zip(near)
        .map(|(s, n)| {
            let name = backend::lean::mine_cluster(&n.stays, &habits)?;
            Ok((s.id, name, n.missed))
        })
        .collect::<Result<_>>()?;
    let names: Vec<(backend::lean::SpotId, String)> = found
        .spots
        .iter()
        .filter_map(|s| Some((s.id, s.intent.clone()?)))
        .chain(
            called
                .iter()
                .filter_map(|(id, m, _)| Some((*id, m.amenity_label.clone()?))),
        )
        .collect();
    let old = backend::learned_places::rows(pool, user_id).await?;
    let learned = backend::lean::focus_join(
        &found.spots,
        &names,
        &sleep_windows,
        &old,
        anchor.timestamp(),
    )?;
    // A place goes by the name of the spot that leads it.
    let called_by = |p: &backend::lean::LearnedPlace| {
        called
            .iter()
            .find(|(id, _, _)| p.spots.first() == Some(id))
            .map(|(_, m, missed)| backend::learned_places::Called {
                label: m.amenity_label.clone(),
                kind: m.amenity_kind.clone(),
                missed: *missed,
            })
            .unwrap_or_default()
    };
    eprintln!(
        "[{user_id}] {} place(s), {} of them named by his stays there, {} the mirror could not \
         fully answer (none there keeps the stored name), {} gone",
        learned.places.len(),
        learned
            .places
            .iter()
            .filter(|p| called_by(p).label.is_some())
            .count(),
        called.iter().filter(|(_, _, missed)| *missed).count(),
        learned.gone.len()
    );
    let priors = serde_json::json!({ "habits": { "events": habits } });
    if let Some(path) = &sinks.priors_out {
        std::fs::write(path, serde_json::to_string(&priors)?)
            .with_context(|| format!("writing {path}"))?;
        eprintln!("[{user_id}] priors -> {path}");
    }
    if let Some(path) = &sinks.places_out {
        let rows: Vec<serde_json::Value> = learned
            .places
            .iter()
            .map(|p| {
                serde_json::json!({
                    "id": p.old_id, "lat": p.lat, "lon": p.lon, "displayName": p.display_name,
                    "sleepHours": p.sleep_hours.round(), "amenityLabel": called_by(p).label,
                    "visits": p.visits.iter()
                        .map(|v| (v.start_ts, v.end_ts, v.lat, v.lon)).collect::<Vec<_>>(),
                })
            })
            .collect();
        std::fs::write(path, serde_json::to_string(&rows)?)
            .with_context(|| format!("writing {path}"))?;
        eprintln!("[{user_id}] places -> {path}");
    }
    if sinks.dry {
        eprintln!("[{user_id}] --dry: NOT writing venue_type_priors, focus_places or focus_visits");
        return Ok(());
    }

    // One transaction: his habits and his places land together, or a half-applied
    // refresh reads as places the user stopped going to.
    let mut tx = pool
        .begin()
        .await
        .context("opening the refresh transaction")?;

    sqlx::query(
        "INSERT INTO venue_type_priors (user_id, priors_json, mined_stays) VALUES (?, ?, ?) \
         ON DUPLICATE KEY UPDATE priors_json = VALUES(priors_json), \
                                 mined_stays = VALUES(mined_stays)",
    )
    .bind(user_id)
    .bind(serde_json::to_string(&priors)?)
    .bind(habit_stays.len() as i64)
    .execute(&mut *tx)
    .await
    .context("writing venue_type_priors")?;

    // ── 8. the places, and his visits to each ──────────────────────────────
    backend::learned_places::store(&mut tx, user_id, &learned.places, &learned.gone, called_by)
        .await?;

    // The residence zone, for read-time fallback. Without a Home the stored value is left alone.
    let home_tz = learned
        .places
        .iter()
        .find(|p| p.display_name.as_deref() == Some("Home"))
        .and_then(|p| zones.zone(p.lat, p.lon));
    if let Some(tz) = &home_tz {
        // In the transaction, so a failed refresh rolls the zone back with the
        // rows it was derived from.
        backend::sync_state::set_with(&mut *tx, user_id, "home_tz", tz)
            .await
            .context("writing home_tz")?;
        eprintln!("[{user_id}] home_tz = {tz}");
    }

    tx.commit().await.context("committing the refresh")?;
    eprintln!(
        "[{user_id}] focus_places refreshed ({} rows)",
        learned.places.len()
    );
    Ok(())
}

/// A stay to be looked up on the map.
struct PendingStay {
    lat: f64,
    lon: f64,
    start_ts: i64,
    end_ts: i64,
    local_hour: i64,
    samples: Vec<(u32, u32)>,
}

impl PendingStay {
    fn with(self, landmarks: serde_json::Value) -> backend::lean::MineStay {
        backend::lean::MineStay {
            start_ts: self.start_ts,
            end_ts: self.end_ts,
            local_hour: self.local_hour,
            duration_sec: self.end_ts - self.start_ts,
            samples: self.samples,
            landmarks,
        }
    }
}

/// Some stays the mirror could answer for, and whether there were others.
#[derive(Default)]
struct MinedStays {
    stays: Vec<backend::lean::MineStay>,
    missed: bool,
}

/// Stays with their local hours. One with no resolvable zone is skipped, not defaulted to UTC:
/// the hour and the opening-hours samples are venue-local, and a wrong clock votes for the
/// wrong venue.
fn pending_stays(
    zones: &backend::tz_lookup::PolygonLookup,
    visits: &[backend::lean::Visit],
) -> Result<Vec<PendingStay>> {
    visits
        .iter()
        .filter_map(|v| zones.zone(v.lat, v.lon).map(|tz| (v, tz)))
        .map(|(v, tz)| {
            let (start, end) = (v.start_ts, v.end_ts);
            Ok(PendingStay {
                lat: v.lat,
                lon: v.lon,
                start_ts: start,
                end_ts: end,
                local_hour: i64::from(backend::timezone::local_hour_of((start + end) / 2, &tz)?),
                samples: backend::timezone::local_stay_samples(start, end, &tz)?,
            })
        })
        .collect()
}

/// Days per PhoneTrack request. Shared chunk bounds are why the fetch dedups.
pub(crate) const FOCUS_FETCH_CHUNK_DAYS: i64 = 7;
/// Days of history mined when the cron passes none.
pub(crate) const FOCUS_DEFAULT_LOOKBACK_DAYS: i64 = 180;

/// Each rail route's track into `rail_route_cache`: one pass pooling every
/// train leg's fixes per route key, then per route the fullest ride the network
/// along it carries whole, matched by likelihood (`Verified.Geo.RailMatch`),
/// else the pooled fixes snapped between its stations (`Verified.Geo.RailSnap`).
///
/// `dry_run` writes nothing to the database, no migration and no question for
/// its queues; `dump` keeps each route's evidence
/// ([`backend::rail_route::Route::to_json`]) in that directory.
pub(crate) async fn refresh_rail_routes(
    window_days: i64,
    dry_run: bool,
    dump: Option<&std::path::Path>,
) -> Result<()> {
    // This pod sets DB_* and NC_* and nothing else. A config that demanded
    // more is what failed `refresh-presence-log` and `refresh-focus-places` in
    // production, both times after the job had done real work.
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    let misses = if dry_run {
        Misses::Forget
    } else {
        backend::schema::migrate(&pool).await?;
        Misses::Queue
    };
    let st = backend::state::AppState::new(pool.clone(), cfg, backend::http::client()?);

    let users: Vec<String> = sqlx::query_scalar("SELECT user_id FROM nc_tokens")
        .fetch_all(&pool)
        .await
        .context("listing users with Nextcloud linked")?;
    if users.is_empty() {
        eprintln!("refresh-rail-routes: no users with Nextcloud linked");
        pool.close().await;
        return Ok(());
    }

    /// One route's pooled evidence: every train leg's fixes on that key, plus a
    /// representative window. The stored geometry carries no timestamps, so any
    /// instance's window will do for the interpolation.
    struct RouteAcc {
        /// Each ride on the key, its fixes in time order.
        rides: Vec<Vec<backend::head::Fix>>,
        start_ts: f64,
        end_ts: f64,
    }
    // Ordered, so the upsert order and the log are stable run to run; this
    // job's output is read by eye when a route looks wrong.
    let mut by_route: std::collections::BTreeMap<String, RouteAcc> =
        std::collections::BTreeMap::new();
    // Counted so an empty result can be told apart from a broken one.
    let (mut days_attempted, mut days_failed) = (0u32, 0u32);
    // The labels that have a track.
    let drawn: std::collections::HashSet<String> =
        sqlx::query_scalar("SELECT route_key FROM rail_route_cache")
            .fetch_all(&pool)
            .await
            .context("reading the labels of rail_route_cache")?
            .into_iter()
            .collect();

    for user_id in &users {
        let tz = backend::sync_state::home_tz(&pool, user_id).await?;
        eprintln!("[{user_id}] scanning {window_days}-day window (tz={tz})");

        // An older day gives only the rides that have no track; the window's give all.
        let today = chrono::Utc::now().date_naive();
        let window = (0..=window_days).map(|k| (today - chrono::Duration::days(k)).to_string());
        let from = today - chrono::Duration::days(window_days);
        let older = backend::rail_route::older_days(&pool, user_id, from, today).await?;
        eprintln!(
            "[{user_id}] and {} older day(s) for rides without a track",
            older.len()
        );
        for (date, all) in window
            .map(|d| (d, true))
            .chain(older.into_iter().map(|d| (d, false)))
        {
            // A day that will not compute is skipped with a warning: the
            // pooled corridor is a union over many days and degrades
            // gracefully.
            days_attempted += 1;
            let result = match compute(&st, user_id, &date, Some(&tz), true, misses).await {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("[{user_id} {date}] velocity failed: {e:#}");
                    days_failed += 1;
                    continue;
                }
            };
            for ride in backend::rail_route::rides_of(&result) {
                if !all && drawn.contains(&ride.key) {
                    continue;
                }
                by_route
                    .entry(ride.key)
                    .or_insert_with(|| RouteAcc {
                        rides: Vec::new(),
                        start_ts: ride.start_ts,
                        end_ts: ride.end_ts,
                    })
                    .rides
                    .push(ride.fixes);
            }
        }
    }
    eprintln!(
        "refresh-rail-routes: {} route key(s) pooled from {days_attempted} day(s), {days_failed} failed",
        by_route.len()
    );

    // Refuse rather than report success on nothing: zero routes is a real
    // answer but looks like every day failing (all days once died on a
    // read-only `/tmp`), so the test is the failure count.
    if days_failed > 0 && days_failed == days_attempted {
        pool.close().await;
        anyhow::bail!(
            "every one of the {days_attempted} day(s) scanned failed to compute — refusing to \
             report a successful refresh over no evidence (#1134)"
        );
    }
    // A majority failing is not fatal — the corridor is a union over many days —
    // but it must be loud: a thin corridor snaps to a worse path, not to none.
    if days_failed * 2 > days_attempted {
        eprintln!(
            "⚠ refresh-rail-routes: {days_failed} of {days_attempted} days failed — the pooled \
             corridor is thinner than it should be and any route snapped from it is suspect"
        );
    }

    let mut routes: Vec<(String, serde_json::Value)> = Vec::new();
    // The rail areas along the rides that the mirror does not hold, queued for
    // `extract-osm`: it holds rails near fixes, and a ride through a tunnel or
    // an hour without a fix has none in its gap.
    let mut wanted: Vec<(String, String, bool)> = Vec::new();
    for (key, acc) in by_route {
        let rides: Vec<Vec<(f64, f64)>> = acc
            .rides
            .iter()
            .map(|r| r.iter().map(|f| (f.lat, f.lon)).collect())
            .collect();
        // Named, so a ride left unresolved can be found: station names, no
        // coordinates.
        eprintln!("route {key}:");
        let route = backend::rail_route::Route {
            net: backend::rail_route::network(&pool, &key, &rides, usize::MAX).await?,
            key: key.clone(),
            start_ts: acc.start_ts,
            end_ts: acc.end_ts,
            rides: acc.rides,
        };
        if let Some(dir) = dump {
            let name: String = key
                .chars()
                .map(|c| if c.is_alphanumeric() { c } else { '-' })
                .collect();
            let file = dir.join(format!("{name}.json"));
            std::fs::write(&file, serde_json::to_vec(&route.to_json())?)
                .with_context(|| format!("writing {}", file.display()))?;
        }
        if !route.net.missing.is_empty() {
            eprintln!(
                "  {} rail area(s) along it are not in the mirror yet",
                route.net.missing.len()
            );
            wanted.extend(route.net.wanted());
        }
        let fixes = route.fixes();
        let sizes: Vec<usize> = route.rides.iter().map(Vec::len).collect();
        let (track, short) = tokio::task::spawn_blocking(move || {
            let track = route.track()?;
            let short = track.geom.as_ref().and_then(|g| route.short_of_m(g));
            anyhow::Ok((track, short))
        })
        .await
        .context("the rail track task")??;
        for why in &track.refused {
            eprintln!("  not matched: {why}");
        }
        match track.ride {
            Some(i) => eprintln!(
                "  matched its ride of {} fixes, of {} ride(s)",
                sizes.get(i).copied().unwrap_or(0),
                sizes.len()
            ),
            None => eprintln!("  snapped between its stations instead"),
        }
        match track.geom {
            Some(geom) => {
                let median = backend::rail_route::median_distance_m(&geom, &fixes)
                    .map_or_else(|| "-".to_string(), |d| format!("{d:.0} m"));
                let (km, longest) = backend::rail_route::length_and_longest_km(&geom);
                eprintln!(
                    "  resolved route → {} pts, {km:.1} km, longest step {longest:.2} km; \
                     its {} historic fixes lie a median {median} from it",
                    geom.len(),
                    fixes.len()
                );
                // Far from either, it shows less of the ride than he took.
                if let Some((board, alight)) = short {
                    eprintln!(
                        "  it begins {board:.0} m from its first station and ends {alight:.0} m \
                         from its last"
                    );
                }
                routes.push((key, serde_json::Value::Array(geom)));
            }
            None => {
                // What the day draws meanwhile: an earlier night's track, which
                // the upsert keeps, or none (the ride is drawn as its fixes).
                let kept: Option<String> = sqlx::query_scalar(
                    "SELECT DATE_FORMAT(computed_at, '%Y-%m-%d') FROM rail_route_cache \
                     WHERE route_key = ?",
                )
                .bind(&key)
                .fetch_optional(&pool)
                .await
                .with_context(|| format!("reading rail_route_cache for {key}"))?;
                eprintln!(
                    "  route left un-snapped ({} historic fixes — thin or disconnected); {}",
                    fixes.len(),
                    kept.map_or_else(
                        || "no earlier track, drawn as its fixes".to_string(),
                        |d| format!("the track of {d} stands")
                    )
                );
            }
        }
    }

    if dry_run {
        eprintln!(
            "dry run: {} route geometries and {} rail area(s) not written",
            routes.len(),
            wanted.len()
        );
        pool.close().await;
        return Ok(());
    }
    if !wanted.is_empty() {
        backend::fetch_queue::record_all(&pool, &wanted).await;
        eprintln!(
            "queued {} rail area(s) the mirror does not hold",
            wanted.len()
        );
    }
    eprintln!(
        "Computed {} route geometries; upserting into rail_route_cache",
        routes.len()
    );
    if !routes.is_empty() {
        // ⚠ Upsert, never wipe-and-rebuild: a DELETE-all dropped every route
        // not ridden inside the window, so older days drew their rides raw, and
        // it would discard the serving path's miss-driven fills.
        let mut tx = pool.begin().await.context("opening the rail transaction")?;
        for (key, geom) in &routes {
            sqlx::query(
                "INSERT INTO rail_route_cache (route_key, geometry_json) VALUES (?, ?) \
                 ON DUPLICATE KEY UPDATE geometry_json = VALUES(geometry_json), \
                                         computed_at = CURRENT_TIMESTAMP",
            )
            .bind(key)
            .bind(serde_json::to_string(geom)?)
            .execute(&mut *tx)
            .await
            .with_context(|| format!("upserting rail route {key}"))?;
        }
        tx.commit().await.context("committing rail_route_cache")?;
    }
    eprintln!("rail_route_cache upserted: {} routes", routes.len());

    pool.close().await;
    Ok(())
}

/// Days of history the rail pass pools by default.
pub(crate) const RAIL_DEFAULT_WINDOW_DAYS: i64 = 21;

/// Rebuild `presence_log` from `decoded_days` over a bounded window, by
/// `Verified.PresenceLog.computeRow`. An upsert, so rows outside the window
/// stay. Order matters: the tie-break keeps the place seen first.
pub(crate) async fn refresh_presence_log(
    pool: &sqlx::MySqlPool,
    lookback: i64,
    only: Option<(&str, &str)>,
) -> Result<()> {
    use sqlx::Row as _;

    backend::schema::migrate(pool).await?;

    // The cutoff is a UTC civil date, whatever anyone's zone.
    let cutoff = (chrono::Utc::now() - chrono::Duration::days(lookback))
        .format("%Y-%m-%d")
        .to_string();
    eprintln!("refresh-presence-log: lookback={lookback}d (cutoff={cutoff})");

    // One day, for the decode worker after it writes that day's decode.
    let days = match only {
        Some((user_id, date)) => sqlx::query(
            "SELECT user_id, date, segments_json FROM decoded_days WHERE user_id = ? AND date = ?",
        )
        .bind(user_id)
        .bind(date)
        .fetch_all(pool)
        .await
        .context("reading decoded_days")?,
        None => {
            sqlx::query("SELECT user_id, date, segments_json FROM decoded_days WHERE date >= ?")
                .bind(&cutoff)
                .fetch_all(pool)
                .await
                .context("reading decoded_days")?
        }
    };
    eprintln!(
        "refresh-presence-log: {} decoded day(s) in window",
        days.len()
    );

    let mut tz_by_user: std::collections::HashMap<String, String> =
        std::collections::HashMap::new();
    let (mut inserted, mut skipped) = (0u32, 0u32);

    for row in days {
        let user_id: String = row.try_get("user_id").context("decoded_days.user_id")?;
        // `date` is a DATE column, read as a string like the rest of this
        // binary does, so the value written back is the value read.
        let date: String = row
            .try_get::<chrono::NaiveDate, _>("date")
            .map(|d| d.format("%Y-%m-%d").to_string())
            .context("decoded_days.date")?;
        let segments_json: String = row
            .try_get("segments_json")
            .context("decoded_days.segments_json")?;

        if !tz_by_user.contains_key(&user_id) {
            let tz = backend::sync_state::home_tz(pool, &user_id).await?;
            tz_by_user.insert(user_id.clone(), tz);
        }
        let tz = &tz_by_user[&user_id];

        // Bad JSON is skipped with a warning; one corrupt day must not stop
        // the rest.
        let Ok(segments) = serde_json::from_str::<serde_json::Value>(&segments_json) else {
            eprintln!("refresh-presence-log: bad JSON for {user_id} {date}");
            skipped += 1;
            continue;
        };

        let Some(r) = backend::lean::presence_row(&segments)? else {
            skipped += 1;
            continue;
        };

        sqlx::query(
            "INSERT INTO presence_log \
               (user_id, date, tz, dominant_place_id, dominant_fraction, \
                end_of_day_place_id, end_of_day_ts, end_of_day_posterior) \
             VALUES (?, ?, ?, ?, ?, ?, FROM_UNIXTIME(?), ?) \
             ON DUPLICATE KEY UPDATE \
               tz = VALUES(tz), \
               dominant_place_id = VALUES(dominant_place_id), \
               dominant_fraction = VALUES(dominant_fraction), \
               end_of_day_place_id = VALUES(end_of_day_place_id), \
               end_of_day_ts = VALUES(end_of_day_ts), \
               end_of_day_posterior = VALUES(end_of_day_posterior)",
        )
        .bind(&user_id)
        .bind(&date)
        .bind(tz)
        .bind(r.dominant_place_id)
        .bind(r.dominant_fraction)
        .bind(r.end_of_day_place_id)
        .bind(r.end_of_day_ts)
        .bind(r.end_of_day_posterior)
        .execute(pool)
        .await
        .with_context(|| format!("writing presence_log for {user_id} {date}"))?;
        inserted += 1;
    }

    eprintln!("refresh-presence-log: inserted {inserted}, skipped {skipped}");
    Ok(())
}

/// Refresh a route mirror (`bus` → `bus_route_cache`, `rail` →
/// `rail_stops_cache`): queue its due tiles for `extract-osm`
/// (`backend::route_mirror`). Fails when most of the area has gone stale
/// (`Verified.Geo.OsmMirrorRefresh`), so tiles that stop being answered show.
pub(crate) async fn refresh_routes(mode: &str, dry_run: bool) -> Result<()> {
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    // A dry run writes nothing, the schema included.
    if !dry_run {
        backend::schema::migrate(&pool).await?;
    }

    let Some(plan) = mirror_plan(&pool).await? else {
        pool.close().await;
        return Ok(());
    };

    // A key the plan can no longer emit will never be refreshed, so retiring
    // it needs only the plan.
    if !dry_run {
        let planned = plan.tiles.iter().map(backend::lean::tile_key).collect();
        let retired =
            backend::route_mirror::retire_unplannable(&pool, mode, &planned, ORPHAN_RETIRE_DAYS)
                .await?;
        // Logged even at zero: a run that retires nothing and one that never
        // reached the retirement must look different.
        eprintln!(
            "{mode}: retired {retired} unplannable row(s) across {} planned tile(s)",
            planned.len()
        );
    }

    let due = due_tiles(&pool, mode, &plan).await?;
    eprintln!(
        "{mode}: {} of {} tiles due (not answered in {REFRESH_DAYS} days)",
        due.len(),
        plan.tiles.len()
    );
    let kind = backend::route_mirror::queue_kind(mode);
    let keys: Vec<String> = due.iter().map(backend::route_mirror::queue_key).collect();
    if dry_run {
        // Every planned tile's key, so one can be asked for by hand.
        for t in &plan.tiles {
            let k = backend::route_mirror::queue_key(t);
            println!("{k}\t{}", if keys.contains(&k) { "due" } else { "fresh" });
        }
        eprintln!("DRY RUN — would queue {} tile(s) under {kind}", keys.len());
    } else {
        // Today's due tiles are the whole question: a tile that left the plan
        // or answered meanwhile is not asked for.
        let dropped = backend::fetch_queue::forget_except(&pool, &kind, &keys).await?;
        let notes: Vec<(String, String, bool)> = keys
            .iter()
            .map(|k| (kind.clone(), k.clone(), false))
            .collect();
        backend::fetch_queue::record_all(&pool, &notes).await;
        eprintln!(
            "{kind}: queued {} tile(s) for extract-osm, dropped {dropped} no longer due",
            keys.len()
        );
    }

    let rows: i64 = match mode {
        "bus" => sqlx::query_scalar("SELECT COUNT(*) FROM bus_route_cache")
            .fetch_one(&pool)
            .await
            .context("counting bus_route_cache")?,
        _ => sqlx::query_scalar("SELECT COUNT(*) FROM rail_stops_cache")
            .fetch_one(&pool)
            .await
            .context("counting rail_stops_cache")?,
    };
    let stale = stale_tiles(&pool, mode, &plan).await?;
    eprintln!(
        "{mode}: {rows} row(s); {stale} of {} tiles not answered in {STALE_DAYS} days",
        plan.tiles.len()
    );
    pool.close().await;
    if let Some(why) = backend::lean::mirror_staleness(rows, stale, plan.tiles.len(), STALE_DAYS)? {
        anyhow::bail!("{why}");
    }
    Ok(())
}

/// Rows a fill statement sets at once: one round trip each over the tunnel.
const FILL_CHUNK: usize = 500;

/// `backend fill-phone-battery`: the phone's battery level onto the fix log's
/// rows of the last `days`, from PhoneTrack, which has had it all along; only
/// where the row has none, so a level the proxy recorded stands. Without
/// `apply` it counts and writes nothing.
pub(crate) async fn fill_phone_battery(user: &str, days: i64, apply: bool) -> Result<()> {
    let cfg = backend::config::Config::from_env().context("reading configuration")?;
    let pool = db::connect(&cfg.db.url())
        .await
        .context("connecting to the database")?;
    // A day's fetch is a few thousand points; a server that stops answering
    // fails the run rather than holding it.
    let http = reqwest::Client::builder()
        .read_timeout(std::time::Duration::from_secs(120))
        .build()
        .context("building the HTTP client")?;
    let pt = backend::nextcloud::phonetrack::PhoneTrack::open(
        http,
        &pool,
        &backend::config::focus_nc_base_url(),
        user,
    )
    .await
    .with_context(|| format!("opening PhoneTrack for {user}"))?;
    let now = chrono::Utc::now().timestamp();
    let (mut found, mut set) = (0usize, 0u64);
    for d in (0..days).rev() {
        let (lo, hi) = (now - (d + 1) * 86_400, now - d * 86_400);
        let fetched = pt
            .fetch_window(&pool, lo, hi - 1)
            .await
            .with_context(|| format!("fetching PhoneTrack {lo}..{hi}"))?;
        // One level an instant, the lower where PhoneTrack holds two.
        let mut by_ts: std::collections::BTreeMap<i64, i64> = std::collections::BTreeMap::new();
        for p in &fetched.points {
            if let Some(b) = p.battery.filter(|b| (0.0..=100.0).contains(b)) {
                let b = b.round() as i64;
                by_ts
                    .entry(p.ts)
                    .and_modify(|x| *x = (*x).min(b))
                    .or_insert(b);
            }
        }
        found += by_ts.len();
        if !apply {
            continue;
        }
        let rows: Vec<(i64, i64)> = by_ts.into_iter().collect();
        for chunk in rows.chunks(FILL_CHUNK) {
            let mut qb =
                sqlx::QueryBuilder::<sqlx::MySql>::new("UPDATE motion_log SET batt = CASE ts ");
            for (ts, b) in chunk {
                qb.push("WHEN ")
                    .push_bind(*ts)
                    .push(" THEN ")
                    .push_bind(*b)
                    .push(" ");
            }
            qb.push("END WHERE user_id = ")
                .push_bind(user)
                .push(" AND batt IS NULL AND ts IN (");
            let mut ids = qb.separated(", ");
            for (ts, _) in chunk {
                ids.push_bind(*ts);
            }
            ids.push_unseparated(")");
            set += qb
                .build()
                .execute(&pool)
                .await
                .context("setting motion_log.batt")?
                .rows_affected();
        }
    }
    println!(
        "fill-phone-battery {user}: {found} PhoneTrack reading(s) with a level over {days} day(s){}",
        if apply {
            format!("; {set} fix-log row(s) set")
        } else {
            " (dry run: nothing written; --apply writes)".into()
        }
    );
    pool.close().await;
    Ok(())
}
