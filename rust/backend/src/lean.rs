//! Calling the Lean decisions.
//!
//! Each function is one typed request to `verified_cli serve`
//! (`{"mode":"backend","op":…}` for the decision tables, `{"mode":…}` for the
//! algorithm modes), so the running backend uses the rules in Lean, not a Rust
//! paraphrase. The process and pool are [`crate::lean_worker`].
//!
//! `init` runs once at startup and a failure there is fatal: a backend that
//! answered "could not decide" per request is worse than one that does not start.

use std::collections::BTreeSet;
use std::sync::{Mutex, OnceLock};

use anyhow::{Context, Result, anyhow};
use health_api::v1::PlaceId;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::value::RawValue;

pub use crate::lean_worker::{Answerer, Ask, Called, Chain, NoAnswers};

/// Start the Lean process. Idempotent; call once at startup.
pub fn init() -> Result<()> {
    crate::lean_worker::init().context("starting verified_cli")
}

/// One decision, sent as `{"mode":"backend","req":…}` through [`serve`] so a
/// traced run records it. Wrapped, not merged: some ops carry their own `mode`.
fn call_raw(request: &impl Serialize) -> Result<String> {
    #[derive(Serialize)]
    struct Wrapped<'a, T> {
        mode: &'static str,
        req: &'a T,
    }
    serve(&serde_json::to_string(&Wrapped {
        mode: "backend",
        req: request,
    })?)
}

/// A dispatch that failed inside Lean reports `{"error": …}`; surface it as one.
fn call_json<T: for<'de> Deserialize<'de>>(request: &impl Serialize) -> Result<T> {
    let raw = call_raw(request)?;
    if let Ok(e) = serde_json::from_str::<LeanError>(&raw) {
        return Err(anyhow!("lean: {}", e.error));
    }
    serde_json::from_str(&raw).with_context(|| format!("decoding lean response: {raw}"))
}

#[derive(Deserialize)]
struct LeanError {
    error: String,
}

/// One Google Health weigh-in (`Verified.Weight.Weigh`). `grams` stays an
/// integer until the `DECIMAL(5,2)` write; a float would round twice.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Weigh {
    pub date: String,
    pub grams: i64,
    /// RFC-3339, used only to order two weigh-ins on the same civil date.
    pub ts: String,
}

/// What [`dedupe_weigh_ins`] answers: the delete boundary and the rows that
/// replace what it deletes.
#[derive(Debug, Deserialize)]
pub struct WeighPlan {
    /// The earliest covered day, or `None` for an empty fetch.
    ///
    /// ⚠ `None` must not be read as "replace everything". A Google outage, a
    /// revoked token and a scope change all return zero points, and treating
    /// that as a boundary would delete every weight row there is.
    #[serde(rename = "replaceFrom")]
    pub replace_from: Option<String>,
    pub kept: Vec<Weigh>,
}

/// See `Verified.Weight.dedupeByDate` / `replaceFrom`.
///
/// Both answers come from one call because they must come from the same dedup:
/// a boundary computed from one pass and rows from another can disagree about
/// which days are covered.
pub fn dedupe_weigh_ins(weigh_ins: &[Weigh]) -> Result<WeighPlan> {
    call_json(&serde_json::json!({
        "op": "dedupeWeighIns", "weighIns": weigh_ins,
    }))
}

#[derive(Deserialize)]
struct OptInt {
    value: Option<i64>,
}

/// `Verified.Civil.midnightUtc`: a `YYYY-MM-DD` as Unix seconds at UTC
/// midnight. An impossible date (30 February) or a non-date is refused, never
/// rolled over.
pub fn midnight_utc(date: &str) -> Result<i64> {
    let r: OptInt = call_json(&serde_json::json!({ "op": "midnightUtc", "date": date }))?;
    r.value
        .ok_or_else(|| anyhow!("not a calendar date: {date:?}"))
}

/// `Verified.VelocityCache.ttlMsFor`: how long a computed day may be reused,
/// plus the LRU bound the host enforces.
///
/// `today` must be the viewer's local civil date (`timezone::local_date_at`),
/// not UTC's: a UTC date is a well-formed argument asking a different question.
pub fn velocity_ttl_ms(date: &str, today: &str) -> Result<(i64, usize)> {
    #[derive(Deserialize)]
    struct Wire {
        value: i64,
        #[serde(rename = "maxEntries")]
        max_entries: i64,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "velocityTtlMs", "date": date, "today": today,
    }))?;
    Ok((w.value, usize::try_from(w.max_entries).unwrap_or(0)))
}

/// `Verified.VelocityCache.isFresh` — may this cached entry still be served?
pub fn velocity_cache_fresh(cached_at_ms: i64, now_ms: i64, ttl_ms: i64) -> Result<bool> {
    let w: BoolWire = call_json(&serde_json::json!({
        "op": "velocityCacheFresh",
        "cachedAtMs": cached_at_ms, "nowMs": now_ms, "ttlMs": ttl_ms,
    }))?;
    Ok(w.value)
}

/// `Verified.Share.dateInShareWindow` — may a share-viewer see this date?
///
/// Only for a session that has a window. A session with no share-viewer is not
/// a viewer with an empty window; asking here about one would turn a missing
/// window into an admitted date.
pub fn date_in_share_window(date: &str, from: &str, to: &str) -> Result<bool> {
    let w: BoolWire = call_json(&serde_json::json!({
        "op": "dateInShareWindow", "date": date, "from": from, "to": to,
    }))?;
    Ok(w.value)
}

#[derive(Deserialize)]
struct BoolWire {
    value: bool,
}

/// `Verified.Session.splitSigned` — the `(value, signature)` framing of a signed
/// cookie.
///
/// Splits on the last separator. The signature is base64url, which has no `.`,
/// so a value containing dots round-trips whole; splitting on the first would
/// verify a truncated value.
pub fn split_signed(signed: &str) -> Result<Option<(String, String)>> {
    #[derive(Deserialize)]
    struct Part {
        value: String,
        sig: String,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Part>,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "splitSigned", "signed": signed }))?;
    Ok(w.value.map(|p| (p.value, p.sig)))
}

/// `Verified.Session.sessionIsValid` — inclusive at the boundary: a row expiring
/// exactly now is still valid.
pub fn session_is_valid(expires_at_ms: i64, now_ms: i64) -> Result<bool> {
    let w: BoolWire = call_json(&serde_json::json!({
        "op": "sessionIsValid", "expiresAtMs": expires_at_ms, "nowMs": now_ms,
    }))?;
    Ok(w.value)
}

/// `Verified.Session.mayProceed`: whether a share viewer may use this method on
/// this path. An unauthenticated request is not a share viewer, so it gets
/// `true`, which is not permission: the session gate runs first.
/// `hides_location` is the link's location switch; `path` is the original
/// request path, `/api` included.
pub fn may_proceed(
    is_share_viewer: bool,
    hides_location: bool,
    method: &str,
    path: &str,
) -> Result<bool> {
    let w: BoolWire = call_json(&serde_json::json!({
        "op": "mayProceed", "isShareViewer": is_share_viewer,
        "hidesLocation": hides_location,
        "method": method, "path": path,
    }))?;
    Ok(w.value)
}

/// `Verified.Share.shareableDateRange`: the inclusive `[from, to]` a share with
/// this `days_back` may show, ending at `today`.
///
/// `None` means share disabled (`days_back ≤ 0`, or an unparseable `today`),
/// not "no window". Reading it as unrestricted inverts the rule.
pub fn shareable_date_range(today: &str, days_back: i64) -> Result<Option<(String, String)>> {
    #[derive(Deserialize)]
    struct Range {
        from: String,
        to: String,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Range>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "shareableDateRange", "today": today, "daysBack": days_back,
    }))?;
    Ok(w.value.map(|r| (r.from, r.to)))
}

/// `Verified.ApiWindow.validateDays`: `None` means reject (`days=400` is a 400),
/// not the default. `raw` is JavaScript's `Number(...)` of the parameter:
/// `None` only when absent, `Some(0.0)` for `""`, so `?days=` is rejected.
pub fn validate_days(raw: Option<f64>) -> Result<Option<i64>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Option<i64>,
    }
    // NaN cannot cross JSON, so it is flagged rather than dropped — a dropped
    // NaN would arrive as absent and become the default.
    let is_nan = raw.is_some_and(f64::is_nan);
    let w: Wire = call_json(&serde_json::json!({
        "op": "validateDays",
        "days": raw.filter(|v| !v.is_nan()),
        "daysNaN": is_nan,
    }))?;
    Ok(w.value)
}

/// `Verified.ApiWindow.earliestVisible` — the earliest date a request may see.
///
/// `share_from` is `None` for the owner. Passing an empty string instead
/// would compare against it and give the same answer by luck rather than by
/// rule.
pub fn earliest_visible(
    today: &str,
    days: i64,
    share_from: Option<&str>,
) -> Result<Option<String>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Option<String>,
    }
    let mut req = serde_json::json!({ "op": "earliestVisible", "today": today, "days": days });
    if let Some(f) = share_from {
        req["shareFrom"] = serde_json::json!(f);
    }
    let w: Wire = call_json(&req)?;
    Ok(w.value)
}

/// `Verified.Session.renewedExpiry` — a used session's new expiry, or `None`
/// when it would move by an hour or less.
pub fn renewed_expiry(expires_at_ms: i64, now_ms: i64) -> Result<Option<i64>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Option<i64>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "renewedExpiry", "expiresAtMs": expires_at_ms, "nowMs": now_ms,
    }))?;
    Ok(w.value)
}

/// The session lifetime, and the cookie spelling that must agree with it.
pub struct SessionPolicy {
    pub ttl_ms: i64,
    pub cookie_max_age_s: i64,
    pub cookie_name: String,
}

/// `Verified.Session`'s constants, fetched rather than restated.
pub fn session_policy() -> Result<SessionPolicy> {
    #[derive(Deserialize)]
    struct Wire {
        value: i64,
        #[serde(rename = "cookieMaxAgeS")]
        cookie_max_age_s: i64,
        #[serde(rename = "cookieName")]
        cookie_name: String,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "sessionTtlMs" }))?;
    Ok(SessionPolicy {
        ttl_ms: w.value,
        cookie_max_age_s: w.cookie_max_age_s,
        cookie_name: w.cookie_name,
    })
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CoverageRow {
    pub min_lat: f64,
    pub max_lat: f64,
    pub min_lon: f64,
    pub max_lon: f64,
    pub fetched_at: Option<i64>,
}

/// The mirror's hold on a search circle for one bucket.
#[derive(Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
pub struct Coverage {
    /// A fresh box contains it (`decideCoverage`): an answer needs no fetch.
    #[serde(rename = "covered")]
    pub fresh: bool,
    /// Some box contains it, expired or not (`OsmCoverage.held`): the mirror
    /// may be read, and an expired one is due its refresh.
    pub held: bool,
}

/// `Verified.Geo.OsmCoverage.decideCoverage`: may the mirror be read here?
/// `false` means nobody fetched this area for this bucket, so a query would
/// return nothing indistinguishable from an empty area; the caller declines.
///
/// `coverage` holds one bucket's rows (boxes are per bucket). `now_ms` is passed
/// in: the host owns the clock, Lean the decision.
pub fn osm_covered(
    lat: f64,
    lon: f64,
    radius_m: f64,
    coverage: &[CoverageRow],
    now_ms: i64,
    has_local_data: bool,
) -> Result<bool> {
    Ok(osm_coverage(lat, lon, radius_m, coverage, now_ms, has_local_data)?.fresh)
}

/// [`osm_covered`] with whether an expired box still holds the area.
pub fn osm_coverage(
    lat: f64,
    lon: f64,
    radius_m: f64,
    coverage: &[CoverageRow],
    now_ms: i64,
    has_local_data: bool,
) -> Result<Coverage> {
    let bits = |v: f64| serde_json::Value::String(v.to_bits().to_string());
    let rows: Vec<serde_json::Value> = coverage
        .iter()
        .map(|c| {
            serde_json::json!([
                bits(c.min_lat),
                bits(c.max_lat),
                bits(c.min_lon),
                bits(c.max_lon),
                c.fetched_at
            ])
        })
        .collect();
    let req = serde_json::json!({
        "mode": "osmcoverage",
        "lat": bits(lat), "lon": bits(lon), "radiusM": bits(radius_m),
        "coverage": rows, "nowMs": now_ms, "hasLocalData": has_local_data,
    });
    let out = serve(&req.to_string()).context("lean serve osmcoverage")?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("osmcoverage answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("osmcoverage: {e}");
    }
    serde_json::from_value(v).context("osmcoverage answer has no `covered` and `held`")
}

/// The tags whose named features are places (`Verified.Geo.Landmarks.VENUE_TAGS`):
/// `(key, values)`, e.g. `("natural", ["beach"])`. An extract run asks once and
/// hands the list to [`crate::osm_mirror::parse_element`] and
/// [`crate::osm_mirror::tag_filters`]; the rule is Lean's.
pub fn venue_tags() -> Result<Vec<(String, Vec<String>)>> {
    #[derive(Deserialize)]
    struct Answer {
        tags: Vec<(String, Vec<String>)>,
    }
    let out = serve(&serde_json::json!({ "mode": "venuetags" }).to_string())
        .context("lean serve venuetags")?;
    let a: Answer = serde_json::from_str(&out).context("venuetags answer")?;
    Ok(a.tags)
}

/// One train leg the serving path should queue a route fill for.
#[derive(Debug, Clone, Deserialize, PartialEq)]
pub struct FillCandidate {
    pub key: String,
    #[serde(rename = "startTs")]
    pub start_ts: i64,
    #[serde(rename = "endTs")]
    pub end_ts: i64,
    /// `(lat, lon)` bit patterns, pooled across legs sharing the key. Left as
    /// the wire spelling: the caller hands them to the corridor query, and
    /// parsing them here would round-trip a float for nothing.
    pub fixes: Vec<(String, String)>,
}

/// `Verified.Geo.RailRouteFill.unsnappedTrainRoutes`: the train legs of a
/// computed day that want a background route fill.
///
/// Wire forms: segments `[mode, refinedMode|null, startTs, endTs,
/// wayName|null, hasSnappedPath]`, points `[ts, latBits, lonBits]`.
/// `hasSnappedPath` is a boolean, so the day's polylines never cross.
pub fn unsnapped_train_routes(
    segments: &[serde_json::Value],
    points: &[serde_json::Value],
) -> Result<Vec<FillCandidate>> {
    #[derive(Deserialize)]
    struct Wire {
        candidates: Vec<FillCandidate>,
    }
    let req = serde_json::json!({
        "mode": "railfill", "segments": segments, "points": points,
    });
    let out = serve(&req.to_string()).context("lean serve railfill")?;
    let v: serde_json::Value = serde_json::from_str(&out).context("railfill answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("railfill: {e}");
    }
    let w: Wire = serde_json::from_value(v).context("railfill answer has no `candidates`")?;
    Ok(w.candidates)
}

/// `Verified.Geo.DayState.clipFuture`: never assert the future. Truncates a
/// state straddling `now_ts` and drops one beyond it. Apply per request after
/// the cache, or the horizon freezes. `states` are the `day` mode's own
/// objects, so unknown fields survive.
pub fn clip_future(states: &[serde_json::Value], now_ts: i64) -> Result<Vec<serde_json::Value>> {
    #[derive(Deserialize)]
    struct Wire {
        states: Vec<serde_json::Value>,
    }
    let req = serde_json::json!({ "mode": "clipfuture", "states": states, "nowTs": now_ts });
    let out = serve(&req.to_string()).context("lean serve clipfuture")?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("clipfuture answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("clipfuture: {e}");
    }
    let w: Wire = serde_json::from_value(v).context("clipfuture answer has no `states`")?;
    Ok(w.states)
}

/// `Verified.Geo.Velocity.watchBatterySeries`: the watch trace for one day.
///
/// `rows` are `[ts|null, level, deviceVersion|null]` with the instant already
/// resolved; a `null` instant is dropped, not guessed. Row order matters: of
/// two rows at one instant, the later is kept. `keep_last` keeps the latest sync
/// at an unchanged level too: what a forecast counts from.
pub fn watch_battery_series(
    rows: &[serde_json::Value],
    start_utc: i64,
    end_utc: i64,
    keep_last: bool,
) -> Result<Vec<(i64, i64)>> {
    #[derive(Deserialize)]
    struct Wire {
        series: Vec<(i64, i64)>,
    }
    let req = serde_json::json!({
        "mode": "watchbattery", "rows": rows,
        "startUtc": start_utc, "endUtc": end_utc, "keepLast": keep_last,
    });
    let out = serve(&req.to_string()).context("lean serve watchbattery")?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("watchbattery answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("watchbattery: {e}");
    }
    let w: Wire = serde_json::from_value(v).context("watchbattery answer has no `series`")?;
    Ok(w.series)
}

/// Where a traced run records the modes it asked for: an absolute path fixed at
/// compile time, since test processes and gate rows run from different
/// directories.
const MODE_TRACE_PATH: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../target/mode-trace.txt");

/// Whether this process records the modes it asks for. Read once.
static MODE_TRACE: OnceLock<bool> = OnceLock::new();

/// The modes this process has already recorded: each is written once per
/// process, so the cost in the fold's inner loop is one set lookup.
static MODE_SEEN: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());

/// The mode of a request: a scan of its head for the hand-written requests,
/// which put `mode` first, else a full parse (a map-built request sorts its
/// keys, putting `mode` deep inside).
fn mode_of(request: &str) -> Option<String> {
    let mut n = request.len().min(8192);
    while n > 0 && !request.is_char_boundary(n) {
        n -= 1;
    }
    if let Some(mode) = mode_after_key(&request[..n]) {
        return Some(mode);
    }
    let v: serde_json::Value = serde_json::from_str(request).ok()?;
    v.get("mode")?.as_str().map(str::to_owned)
}

/// `"mode"` followed by a colon and a string literal, or nothing.
///
/// A mode name is `[a-z]+` in every arm of the table, so there are no escapes
/// to unpick here — a quote ends it.
fn mode_after_key(head: &str) -> Option<String> {
    let after = &head[head.find("\"mode\"")? + 6..];
    let after = after.trim_start().strip_prefix(':')?.trim_start();
    let body = after.strip_prefix('"')?;
    Some(body[..body.find('"')?].to_owned())
}

/// Record that something asked for this mode, if this run is tracing. At the
/// one point every caller funnels through, because several callers build the
/// mode name from a parameter that no source scan can follow.
fn record_mode(request: &str) {
    if !*MODE_TRACE.get_or_init(|| std::env::var_os("HEALTH_MODE_TRACE").is_some()) {
        return;
    }
    let Some(mode) = mode_of(request) else { return };
    let mut seen = MODE_SEEN.lock().unwrap_or_else(|e| e.into_inner());
    if !seen.insert(mode.clone()) {
        return;
    }
    drop(seen);
    let who = std::env::current_exe()
        .ok()
        .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
        .unwrap_or_else(|| "?".to_owned());
    // One `write_all` of a short line onto an append descriptor: atomic, where
    // `writeln!`'s two writes could interleave with other processes'.
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(MODE_TRACE_PATH)
    {
        use std::io::Write;
        let _ = f.write_all(format!("{mode}\t{who}\n").as_bytes());
    }
}

/// Ask the Lean algorithm mode table one question.
///
/// The request is the same object `verified_cli serve` reads off a line
/// (`{"mode": "focus", …}`); the reply is the body of its `result`, verbatim.
/// A mode that asks the host something gets a decline — the day fold, which
/// does ask, goes through [`serve_with`].
pub fn serve(request: &str) -> Result<String> {
    record_mode(request);
    crate::lean_worker::call_plain(request)
}

/// [`serve`], answering the asks the mode makes mid-request.
pub fn serve_with(request: &str, answerer: &mut dyn Answerer) -> Result<Called> {
    record_mode(request);
    crate::lean_worker::call(request, answerer)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub enum RowShape {
    #[serde(rename = "num")]
    Num,
    #[serde(rename = "str")]
    Str,
    #[serde(rename = "bigintStr")]
    BigintStr,
    #[serde(rename = "decimalStr")]
    DecimalStr,
    #[serde(rename = "dateIso")]
    DateIso,
    #[serde(rename = "dateTimeIso")]
    DateTimeIso,
}

/// `Verified.RowShape.shapeOf` for every column of a result set, in one call.
///
/// `None` means refuse, not "render null". An unmapped SQL type is one whose
/// rendering nobody has checked against production, and the wrong guess is
/// invisible: a well-formed response carrying the wrong JSON type.
pub fn row_shapes(sql_types: &[&str]) -> Result<Vec<Option<RowShape>>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<Option<RowShape>>,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "rowShapes", "types": sql_types }))?;
    if w.value.len() != sql_types.len() {
        anyhow::bail!(
            "rowShapes: asked for {} column(s), got {}",
            sql_types.len(),
            w.value.len()
        );
    }
    Ok(w.value)
}

/// `Verified.RowShape.formatDateIso` — a DATE, as production ships it.
///
/// Not on the serving path. `crate::row_json` formats these inline, because a
/// day of intraday heart rate is thousands of values and a host call each would
/// be thousands of round trips. This exists so the test can hold that inline
/// formatter against Lean over a corpus.
// dev-lint: allow-test-only the rule `row_json`'s own formatter is held against
pub fn format_date_iso(y: i64, m: i64, d: i64) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "formatIso", "parts": [y, m, d] }))?;
    Ok(w.value)
}

/// `Verified.RowShape.formatDateTimeIso`. See [`format_date_iso`] on why this is
/// not what serves.
// dev-lint: allow-test-only the rule `row_json`'s own formatter is held against
pub fn format_date_time_iso(
    y: i64,
    m: i64,
    d: i64,
    h: i64,
    mi: i64,
    s: i64,
    ms: i64,
) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire =
        call_json(&serde_json::json!({ "op": "formatIso", "parts": [y, m, d, h, mi, s, ms] }))?;
    Ok(w.value)
}

/// `Verified.Civil.addDays date 1` — the exclusive end of a single day's window.
///
/// Civil-calendar arithmetic, not `+86400`. The two agree except across a DST
/// boundary, which is exactly where a day's rows would go missing or double.
pub fn next_day(date: &str) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "nextDay", "date": date }))?;
    Ok(w.value)
}

/// `Verified.LocationTail`'s constants, restated rather than fetched per poll;
/// `tests/suite/location_tail.rs` asserts each against Lean.
pub const TAIL_MAX_POINTS: i64 = 2000;
pub const LATEST_FIX_TTL_MS: i64 = 10_000;
pub const TAIL_TTL_MS: i64 = 10_000;

/// `Verified.LocationTail`'s constants, from Lean. Used by the test that pins
/// the consts above.
// dev-lint: allow-test-only the rule the constants above are held against
pub fn location_policy() -> Result<(i64, i64, i64)> {
    #[derive(Deserialize)]
    struct Wire {
        #[serde(rename = "tailMaxPoints")]
        tail_max_points: i64,
        #[serde(rename = "latestFixTtlMs")]
        latest_fix_ttl_ms: i64,
        #[serde(rename = "tailTtlMs")]
        tail_ttl_ms: i64,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "locationPolicy" }))?;
    Ok((w.tail_max_points, w.latest_fix_ttl_ms, w.tail_ttl_ms))
}

/// `Verified.LocationTail.tailAfter` — the reference tail, for the drift test.
// dev-lint: allow-test-only the rule `location_cache::tail_after` is held against
pub fn tail_after_ref(tss: &[i64], since: i64) -> Result<Vec<i64>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<i64>,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "tailAfter", "tss": tss, "since": since }))?;
    Ok(w.value)
}

/// `Verified.Civil.addDays date (-1)`.
pub fn prev_day(date: &str) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "prevDay", "date": date }))?;
    Ok(w.value)
}

/// `Verified.Connection.statusOf` — is a linked account working?
///
/// `stored` is `None` for no row. Passing an empty string instead would take
/// the fall-through and report a connection that does not exist as `active`.
pub fn connection_status(stored: Option<&str>) -> Result<(String, bool)> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
        linked: bool,
    }
    let mut req = serde_json::json!({ "op": "connectionStatus" });
    if let Some(s) = stored {
        req["stored"] = serde_json::json!(s);
    }
    let w: Wire = call_json(&req)?;
    Ok((w.value, w.linked))
}

/// `Verified.Share.buildShareUrl` — the link a recipient is sent.
pub fn build_share_url(base_url: &str, token: &str) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(
        &serde_json::json!({ "op": "buildShareUrl", "baseUrl": base_url, "token": token }),
    )?;
    Ok(w.value)
}

/// `Verified.Share.clampShareDaysBack`. Clamps, where [`validate_days`]
/// rejects: a share's `daysBack: 400` is narrowed to 365, a read's `?days=400`
/// is an error. `None` means not a finite number at all.
pub fn clamp_share_days_back(days_back: Option<i64>) -> Result<Option<i64>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Option<i64>,
    }
    let mut req = serde_json::json!({ "op": "clampShareDaysBack" });
    if let Some(d) = days_back {
        req["daysBack"] = serde_json::json!(d);
    }
    let w: Wire = call_json(&req)?;
    Ok(w.value)
}

/// `Verified.LogLine.oneLine`: flatten client text into one log field. The
/// security boundary of `/api/telemetry`; its Unicode rules live in Lean only.
pub fn one_line(raw: &str, max: i64) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "oneLine", "raw": raw, "max": max }))?;
    Ok(w.value)
}

/// `Verified.PhoneTrackPrefs.dateminDate` — which local day the map opens on.
///
/// `hour` and `(y, m, d)` must already be local. Lean has no zone database.
pub fn phonetrack_datemin(y: i64, m: i64, d: i64, hour: i64) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let w: Wire = call_json(
        &serde_json::json!({ "op": "phonetrackDatemin", "y": y, "m": m, "d": d, "hour": hour }),
    )?;
    Ok(w.value)
}

/// `Verified.Login.validateReturnTo` — the open-redirect guard.
///
/// Always answers a safe path, so callers redirect unconditionally. A host
/// that "optimised away" this call for an input that looks fine would be
/// deciding the security question itself.
pub fn validate_return_to(return_to: Option<&str>) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let mut req = serde_json::json!({ "op": "validateReturnTo" });
    if let Some(r) = return_to {
        req["returnTo"] = serde_json::json!(r);
    }
    let w: Wire = call_json(&req)?;
    Ok(w.value)
}

/// `Verified.Login.encodePending` — the pending-login cookie payload.
pub fn encode_pending(
    expires_at: i64,
    nonce: &str,
    retried: bool,
    return_to: Option<&str>,
) -> Result<String> {
    #[derive(Deserialize)]
    struct Wire {
        value: String,
    }
    let mut req = serde_json::json!({
        "op": "encodePending", "expiresAt": expires_at, "nonce": nonce, "retried": retried
    });
    if let Some(r) = return_to {
        req["returnTo"] = serde_json::json!(r);
    }
    let w: Wire = call_json(&req)?;
    Ok(w.value)
}

/// A decoded pending login.
pub struct Pending {
    pub expires_at: i64,
    pub nonce: String,
    /// Already sent back once for a missing `state`; a second miss is refused.
    pub retried: bool,
    pub return_to: Option<String>,
}

/// `Verified.Login.decodePending`. `None` when the payload is malformed.
pub fn decode_pending(raw: &str) -> Result<Option<Pending>> {
    #[derive(Deserialize)]
    struct Inner {
        #[serde(rename = "expiresAt")]
        expires_at: i64,
        nonce: String,
        retried: bool,
        #[serde(rename = "returnTo")]
        return_to: Option<String>,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Inner>,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "decodePending", "raw": raw }))?;
    Ok(w.value.map(|i| Pending {
        expires_at: i.expires_at,
        nonce: i.nonce,
        retried: i.retried,
        return_to: i.return_to,
    }))
}

/// `Verified.Login.Callback` — what a callback may do with its pending login.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Callback {
    /// `state` matched: exchange the code.
    Accept,
    /// `state` was lost: drop the code and authorize again, once.
    Retry,
    Refuse,
}

/// `Verified.Login.acceptPending` — what may this callback do?
///
/// `state` is `None` when Nextcloud dropped it, which is the normal case for
/// a browser with no NC session. Sending an empty string is treated the same:
/// retried once, never accepted.
pub fn accept_pending(
    expires_at: i64,
    nonce: &str,
    retried: bool,
    state: Option<&str>,
    now_ms: i64,
) -> Result<Callback> {
    #[derive(Deserialize)]
    struct Wire {
        value: Callback,
    }
    let mut req = serde_json::json!({
        "op": "acceptPending", "expiresAt": expires_at, "nonce": nonce,
        "retried": retried, "nowMs": now_ms
    });
    if let Some(s) = state {
        req["state"] = serde_json::json!(s);
    }
    let w: Wire = call_json(&req)?;
    Ok(w.value)
}

/// `Verified.Login.PENDING_TTL_MS`.
pub fn pending_ttl_ms() -> Result<i64> {
    #[derive(Deserialize)]
    struct Wire {
        value: i64,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "pendingTtlMs" }))?;
    Ok(w.value)
}

/// One metric's latest reading, the day it is of, and the baseline behind it.
pub struct Stat {
    pub latest: f64,
    pub latest_on: String,
    pub mean: f64,
    pub sd: f64,
    pub n: i64,
}

/// The raw recovery picture as of one morning.
pub struct RecoveryAsOf {
    pub as_of: String,
    pub sleep_hours: Option<f64>,
    /// The day that sleep is of.
    pub sleep_on: Option<String>,
    pub hrv: Option<Stat>,
    pub resting_hr: Option<Stat>,
}

/// A `Float` that crossed as its IEEE-754 bit pattern.
///
/// The pattern is a decimal string, not a number: it reaches 2^64, well past
/// the 2^53 JSON integers are exact to, so a bare number would be re-rounded on
/// the way through. See `ServeEntry`'s float-bit-transport note.
fn f64_from_bits_str(s: &str) -> Result<f64> {
    let bits: u64 = s
        .parse()
        .with_context(|| format!("{s:?} is not an IEEE-754 bit pattern"))?;
    Ok(f64::from_bits(bits))
}

/// An `f64` as Lean writes it: the decimal of its IEEE-754 bit pattern. A
/// string that is not one fails the decode, so it cannot stand in as 0.0.
/// [`crate::fold_payload::bits`] writes the same string back.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(try_from = "String")]
pub struct Bits(pub f64);

impl Serialize for Bits {
    fn serialize<S: serde::Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.collect_str(&self.0.to_bits())
    }
}

impl TryFrom<String> for Bits {
    type Error = anyhow::Error;
    fn try_from(s: String) -> Result<Self> {
        f64_from_bits_str(&s).map(Bits)
    }
}

/// A `path` of `[latBits, lonBits, …]` vertices as the `{lat, lon}` list the
/// rail cache stores. A malformed vertex fails the decode rather than leaving
/// the line one vertex short.
fn path_lat_lon(path: &serde_json::Value, mode: &str) -> Result<Vec<serde_json::Value>> {
    let verts: Vec<Vec<Bits>> = serde_json::from_value(path.clone())
        .with_context(|| format!("{mode}: a path vertex is not bit patterns"))?;
    verts
        .iter()
        .map(|v| match v.as_slice() {
            [lat, lon, ..] => Ok(serde_json::json!({ "lat": lat.0, "lon": lon.0 })),
            _ => Err(anyhow!("{mode}: a path vertex has no lat/lon")),
        })
        .collect()
}

/// `Verified.Recovery.recoveryAsOf` — three streams, judged as of `day`.
///
/// Answers numbers only. Composing a readiness score is the caller's job and
/// must stay there, or the two apps drift on what a bad day means.
pub fn recovery_as_of(
    day: &str,
    hrv: &[(String, Option<f64>)],
    rhr: &[(String, Option<f64>)],
    sleep: &[(String, Option<f64>)],
) -> Result<RecoveryAsOf> {
    #[derive(Deserialize)]
    struct WireStat {
        #[serde(rename = "latestBits")]
        latest_bits: String,
        #[serde(rename = "latestOn")]
        latest_on: String,
        #[serde(rename = "meanBits")]
        mean_bits: String,
        #[serde(rename = "sdBits")]
        sd_bits: String,
        n: i64,
    }
    #[derive(Deserialize)]
    struct Wire {
        #[serde(rename = "asOf")]
        as_of: String,
        #[serde(rename = "sleepHoursBits")]
        sleep_hours_bits: Option<String>,
        #[serde(rename = "sleepOn")]
        sleep_on: Option<String>,
        hrv: Option<WireStat>,
        #[serde(rename = "restingHr")]
        resting_hr: Option<WireStat>,
    }

    let ser = |xs: &[(String, Option<f64>)]| -> Vec<serde_json::Value> {
        xs.iter()
            .map(|(d, v)| serde_json::json!({ "date": d, "value": v }))
            .collect()
    };
    let w: Wire = call_json(&serde_json::json!({
        "op": "recoveryAsOf", "day": day,
        "hrv": ser(hrv), "rhr": ser(rhr), "sleep": ser(sleep),
    }))?;

    let stat = |s: Option<WireStat>| -> Result<Option<Stat>> {
        match s {
            None => Ok(None),
            Some(s) => Ok(Some(Stat {
                latest: f64_from_bits_str(&s.latest_bits)?,
                latest_on: s.latest_on,
                mean: f64_from_bits_str(&s.mean_bits)?,
                sd: f64_from_bits_str(&s.sd_bits)?,
                n: s.n,
            })),
        }
    };
    Ok(RecoveryAsOf {
        as_of: w.as_of,
        sleep_hours: w
            .sleep_hours_bits
            .as_deref()
            .map(f64_from_bits_str)
            .transpose()?,
        sleep_on: w.sleep_on,
        hrv: stat(w.hrv)?,
        resting_hr: stat(w.resting_hr)?,
    })
}

/// `Verified.Recovery.spanIsAnswerable` — is this range answerable in one call?
pub fn recovery_span_ok(from: &str, to: &str) -> Result<bool> {
    #[derive(Deserialize)]
    struct Wire {
        value: bool,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "recoverySpan", "from": from, "to": to }))?;
    Ok(w.value)
}

/// How the place picker renders one mined place.
pub struct PlaceProjection {
    pub label: String,
    pub named: bool,
    pub category: Option<String>,
}

/// `placeLabel` / `isNamedPlace` / `categoryOfSubtype`, in one call.
///
/// `label` and `named` answer different questions. A bare "Stay" has a label
/// so the row renders, and is not `named` so a picker can hide it — several
/// Stays are indistinguishable to a person choosing between them.
pub fn place_projection(
    display_name: Option<&str>,
    amenity_label: Option<&str>,
    amenity_kind: Option<&str>,
) -> Result<PlaceProjection> {
    #[derive(Deserialize)]
    struct Wire {
        label: String,
        named: bool,
        category: Option<String>,
    }
    let mut req = serde_json::json!({ "op": "placeProjection" });
    if let Some(v) = display_name {
        req["displayName"] = serde_json::json!(v);
    }
    if let Some(v) = amenity_label {
        req["amenityLabel"] = serde_json::json!(v);
    }
    if let Some(v) = amenity_kind {
        req["amenityKind"] = serde_json::json!(v);
    }
    let w: Wire = call_json(&req)?;
    Ok(PlaceProjection {
        label: w.label,
        named: w.named,
        category: w.category,
    })
}

/// A focus place, as the presence selector reads it.
pub struct PresencePlace {
    pub id: PlaceId,
    pub display_name: Option<String>,
    pub amenity_label: Option<String>,
    pub lat: f64,
    pub lon: f64,
}

/// The place the user is standing in.
pub struct CurrentPlace {
    pub id: PlaceId,
    pub label: String,
    pub display_name: Option<String>,
    pub amenity_label: Option<String>,
    pub lat: f64,
    pub lon: f64,
    pub distance_m: f64,
}

/// `Verified.Geo.CurrentPlace.pickCurrentPlace` — nearest within 100 m.
///
/// Coordinates cross as IEEE-754 bit patterns: the seventh decimal of a fix
/// moves which place wins, and a JSON number would be re-rounded on the way.
pub fn pick_current_place(
    lat: f64,
    lon: f64,
    places: &[PresencePlace],
) -> Result<Option<CurrentPlace>> {
    #[derive(Deserialize)]
    struct Inner {
        id: PlaceId,
        label: String,
        #[serde(rename = "displayName")]
        display_name: Option<String>,
        #[serde(rename = "amenityLabel")]
        amenity_label: Option<String>,
        #[serde(rename = "centroidLatBits")]
        lat_bits: String,
        #[serde(rename = "centroidLonBits")]
        lon_bits: String,
        #[serde(rename = "distanceMBits")]
        distance_bits: String,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Inner>,
    }
    let wire_places: Vec<serde_json::Value> = places
        .iter()
        .map(|p| {
            serde_json::json!({
                "id": p.id,
                "displayName": p.display_name,
                "amenityLabel": p.amenity_label,
                "latBits": p.lat.to_bits().to_string(),
                "lonBits": p.lon.to_bits().to_string(),
            })
        })
        .collect();
    let w: Wire = call_json(&serde_json::json!({
        "op": "pickCurrentPlace",
        "latBits": lat.to_bits().to_string(),
        "lonBits": lon.to_bits().to_string(),
        "places": wire_places,
    }))?;
    Ok(match w.value {
        None => None,
        Some(i) => Some(CurrentPlace {
            id: i.id,
            label: i.label,
            display_name: i.display_name,
            amenity_label: i.amenity_label,
            lat: f64_from_bits_str(&i.lat_bits)?,
            lon: f64_from_bits_str(&i.lon_bits)?,
            distance_m: f64_from_bits_str(&i.distance_bits)?,
        }),
    })
}

/// `Verified.Journeys.windowDays` — how many days `/internal/v1/journeys` reads.
pub fn journeys_window(asked: Option<u32>) -> Result<u32> {
    #[derive(Deserialize)]
    struct Wire {
        value: u32,
    }
    let w: Wire = call_json(&serde_json::json!({ "op": "journeysWindow", "days": asked }))?;
    Ok(w.value)
}

/// One decoded segment, as `Verified.Journeys.nowAt` answers it.
pub struct NowSegment {
    pub mode: String,
    pub line: Option<String>,
    pub place_id: Option<PlaceId>,
    pub start: i64,
    pub stop: i64,
}

/// `Verified.Journeys.nowAt` — the segment holding `as_of`, cut there.
pub fn journeys_now(segments: &serde_json::Value, as_of: i64) -> Result<Option<NowSegment>> {
    #[derive(Deserialize)]
    struct Seg {
        mode: String,
        line: Option<String>,
        #[serde(rename = "placeId")]
        place_id: Option<PlaceId>,
        start: i64,
        stop: i64,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Seg>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "journeysNow", "asOf": as_of, "segments": segments,
    }))?;
    Ok(w.value.map(|s| NowSegment {
        mode: s.mode,
        line: s.line,
        place_id: s.place_id,
        start: s.start,
        stop: s.stop,
    }))
}

/// `Verified.InternalAccess.mayRead` — may `service` read `endpoint`?
pub fn internal_may(service: &str, endpoint: &str) -> Result<bool> {
    #[derive(Deserialize)]
    struct Wire {
        value: bool,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "internalMay", "service": service, "endpoint": endpoint,
    }))?;
    Ok(w.value)
}

/// What `Verified.Journeys.summarise` found.
pub struct JourneysSummary {
    pub n: u32,
    pub access: Option<health_api::v1::Spread>,
    pub walking: Option<health_api::v1::Spread>,
    pub by_first_line: Vec<health_api::v1::ByLine>,
}

/// `Verified.Journeys.summarise` over every journey from place `from` to place
/// `to` in `days`, each a day's `decoded_days.segments_json` as stored.
pub fn journeys(from: PlaceId, to: PlaceId, days: &[serde_json::Value]) -> Result<JourneysSummary> {
    #[derive(Deserialize)]
    struct WireSpread {
        n: u32,
        #[serde(rename = "medianBits")]
        median: Bits,
        #[serde(rename = "p80Bits")]
        p80: Bits,
        #[serde(rename = "p90Bits")]
        p90: Bits,
    }
    #[derive(Deserialize)]
    struct WireLine {
        line: String,
        door: WireSpread,
    }
    #[derive(Deserialize)]
    struct Wire {
        n: u32,
        access: Option<WireSpread>,
        walking: Option<WireSpread>,
        #[serde(rename = "byFirstLine")]
        by_first_line: Vec<WireLine>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "journeys", "from": from, "to": to, "days": days,
    }))?;
    let spread = |s: WireSpread| health_api::v1::Spread {
        n: s.n,
        median_min: s.median.0,
        p80_min: s.p80.0,
        p90_min: s.p90.0,
    };
    Ok(JourneysSummary {
        n: w.n,
        access: w.access.map(spread),
        walking: w.walking.map(spread),
        by_first_line: w
            .by_first_line
            .into_iter()
            .map(|l| health_api::v1::ByLine {
                line: l.line,
                door_to_door: spread(l.door),
            })
            .collect(),
    })
}

/// One retained GPS fix, as the owntracks decision reads it.
pub struct OwntracksFix {
    pub ts: i64,
    pub lat: f64,
    pub lon: f64,
    pub vel: Option<f64>,
    pub trigger: Option<String>,
    pub monitoring_mode: Option<i64>,
}

/// What to tell the phone.
pub struct OwntracksConfig {
    pub profile: String,
    pub monitoring: i64,
    pub move_mode_locator_interval: Option<i64>,
}

/// `Verified.Owntracks.decideRemoteConfig`: how hard the phone should look,
/// from the whole pruned history. Coordinates cross as bit patterns, since a
/// re-rounded one can move the straightness ratio across the walking bar.
/// `local_hour` is the phone's local hour; `None` reads as daytime.
pub fn owntracks_config(
    history: &[OwntracksFix],
    prev_profile: Option<&str>,
    local_hour: Option<u32>,
) -> Result<OwntracksConfig> {
    #[derive(Deserialize)]
    struct Wire {
        profile: String,
        monitoring: i64,
        #[serde(rename = "moveModeLocatorInterval")]
        interval: Option<i64>,
    }
    let wire_history: Vec<serde_json::Value> = history
        .iter()
        .map(|f| {
            serde_json::json!({
                "ts": f.ts,
                "latBits": f.lat.to_bits().to_string(),
                "lonBits": f.lon.to_bits().to_string(),
                "velBits": f.vel.map(|v| v.to_bits().to_string()),
                "trigger": f.trigger,
                "monitoringMode": f.monitoring_mode,
            })
        })
        .collect();
    let mut req = serde_json::json!({
        "op": "owntracksConfig",
        "history": wire_history,
        "localHour": local_hour,
    });
    if let Some(p) = prev_profile {
        req["prevProfile"] = serde_json::json!(p);
    }
    let w: Wire = call_json(&req)?;
    Ok(OwntracksConfig {
        profile: w.profile,
        monitoring: w.monitoring,
        move_mode_locator_interval: w.interval,
    })
}

/// `Verified.Owntracks.silentSince`: the last fix of a phone that has gone silent
/// since, `None` while it reports as it is asked to.
pub fn phone_silent_since(last: i64, now: i64) -> Result<Option<i64>> {
    let r: OptInt = call_json(&serde_json::json!({
        "op": "phoneSilentSince", "last": last, "now": now,
    }))?;
    Ok(r.value)
}

/// The phone's last fix that carried a speed, and how many walks there were since: none of
/// them has one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LastSpeed {
    pub ts: i64,
    pub walks: u64,
}

/// `Verified.Owntracks.noGpsSince`: the last speed of a phone whose GPS has been dead since,
/// `None` while it works or too little was walked to say.
pub fn phone_no_gps_since(speed: LastSpeed) -> Result<Option<i64>> {
    let r: OptInt = call_json(&serde_json::json!({
        "op": "phoneNoGpsSince", "lastSpeed": speed.ts, "walks": speed.walks,
    }))?;
    Ok(r.value)
}

/// What the owner is told of a trouble with the phone (`Verified.Owntracks.Word`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(tag = "word", rename_all = "camelCase")]
pub enum PhoneWord {
    /// It is there since; `quiet`: without a sound.
    Tell {
        since: i64,
        quiet: bool,
    },
    /// It is over: what was said of it goes.
    TakeBack,
    Nothing,
}

/// `Verified.Owntracks.silenceWord`: `hour` is the local one, `told` the silence last told of
/// and not taken back.
pub fn phone_silence_word(
    last_fix: i64,
    now: i64,
    hour: Option<u32>,
    told: Option<i64>,
) -> Result<PhoneWord> {
    call_json(&serde_json::json!({
        "op": "phoneSilenceWord", "lastFix": last_fix, "now": now, "hour": hour, "told": told,
    }))
}

/// `Verified.Owntracks.gpsWord`, as [`phone_silence_word`].
pub fn phone_gps_word(speed: LastSpeed, hour: Option<u32>, told: Option<i64>) -> Result<PhoneWord> {
    call_json(&serde_json::json!({
        "op": "phoneGpsWord", "lastSpeed": speed.ts, "walks": speed.walks, "hour": hour,
        "told": told,
    }))
}

/// How long a device's OwnTracks fix history is kept, in seconds.
pub fn owntracks_history_max_age_sec() -> i64 {
    600
}

/// `Verified.PresenceLog.computeRow`: one day's decoded segments rolled up.
/// `None` is an answer: a day with nothing over a minute has no row.
///
/// Segments must arrive in the decoder's order: a tie on minutes keeps the
/// place seen first.
pub struct PresenceRow {
    pub dominant_place_id: Option<PlaceId>,
    pub dominant_fraction: f64,
    pub end_of_day_place_id: Option<PlaceId>,
    pub end_of_day_ts: Option<i64>,
    pub end_of_day_posterior: f64,
}

pub fn presence_row(segments: &serde_json::Value) -> Result<Option<PresenceRow>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Option<Inner>,
    }
    #[derive(Deserialize)]
    struct Inner {
        #[serde(rename = "dominantPlaceId")]
        dominant_place_id: Option<PlaceId>,
        #[serde(rename = "dominantFractionBits")]
        dominant_fraction_bits: String,
        #[serde(rename = "endOfDayPlaceId")]
        end_of_day_place_id: Option<PlaceId>,
        #[serde(rename = "endOfDayTs")]
        end_of_day_ts: Option<i64>,
        #[serde(rename = "endOfDayPosteriorBits")]
        end_of_day_posterior_bits: String,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "presenceRow",
        "segments": segments,
    }))?;
    // Fractions cross as bit patterns, so the DECIMAL column gets the exact
    // ratio.
    let bits = |s: &str| -> Result<f64> {
        Ok(f64::from_bits(s.parse::<u64>().with_context(|| {
            format!("presenceRow: {s:?} is not a bit pattern")
        })?))
    };
    Ok(match w.value {
        None => None,
        Some(v) => Some(PresenceRow {
            dominant_place_id: v.dominant_place_id,
            dominant_fraction: bits(&v.dominant_fraction_bits)?,
            end_of_day_place_id: v.end_of_day_place_id,
            end_of_day_ts: v.end_of_day_ts,
            end_of_day_posterior: bits(&v.end_of_day_posterior_bits)?,
        }),
    })
}

/// `Verified.Geo.LineStations.lineNamesMatching` — every mirror line name whose
/// text contains this line's base token.
///
/// The caller feeds the result straight into an indexed `name IN (…)`. Doing
/// the same match in SQL as `LIKE '%base%'` cannot use the name index and scans
/// every railway row; that is the whole reason this step is separate.
pub fn line_names_matching(line: &str, all_names: &[String]) -> Result<Vec<String>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<String>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "lineNamesMatching",
        "line": line,
        "allNames": all_names,
    }))?;
    Ok(w.value)
}

/// `Verified.Geo.LineStations.filterStationsByLineProximity`: the stations a
/// line's track passes within 300 m of. Coordinates cross as bit patterns, since
/// a re-rounded one moves which stations a line serves. Order is part of the
/// answer: journey resolution reads positions from it.
pub fn filter_stations_by_line_proximity(
    stations: &[serde_json::Value],
    ways: &[serde_json::Value],
) -> Result<Vec<serde_json::Value>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<serde_json::Map<String, serde_json::Value>>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "filterStationsByLineProximity",
        "stations": stations,
        "ways": ways,
    }))?;
    // Back to the shape `fold_payload::stations_on_line` writes and
    // `DayEntry.parseLineStation` reads: `[name, latBits, lonBits]`.
    Ok(w.value
        .into_iter()
        .map(|m| {
            serde_json::json!([
                m.get("name").cloned().unwrap_or_default(),
                m.get("latBits").cloned().unwrap_or_default(),
                m.get("lonBits").cloned().unwrap_or_default(),
            ])
        })
        .collect())
}

/// `Verified.Geo.Landmarks.shapeLandmarks`: the venues near a stay, which name
/// it.
///
/// Scored rows arrive under `rows`, with `distanceM` as a bit pattern.
/// Reading either wrongly yields an empty list, which claims "no venues here"
/// instead of declining.
pub fn shape_landmarks(
    points: &serde_json::Value,
    lines: &serde_json::Value,
) -> Result<serde_json::Value> {
    // A spatial answer without `rows`, or a row without its distance, is a
    // malformed answer: read as empty or as zero it would claim "no venues
    // here", or put a venue on the stay itself.
    let feats = |v: &serde_json::Value, is_point: bool| -> Result<Vec<serde_json::Value>> {
        v.get("rows")
            .and_then(serde_json::Value::as_array)
            .context("shapeLandmarks: a spatial answer without rows")?
            .iter()
            .map(|r| {
                Ok(serde_json::json!({
                    "name": r.get("name").and_then(serde_json::Value::as_str),
                    // Already `[[k, v], …]` from the scored row.
                    "tags": r.get("tags").cloned().unwrap_or_else(|| serde_json::json!([])),
                    "distBits": r
                        .get("distanceM")
                        .and_then(serde_json::Value::as_str)
                        .context("shapeLandmarks: a scored row without distanceM")?,
                    // Only line rows carry it: a point encloses nothing.
                    "encloses": r
                        .get("encloses")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(false),
                    "isPoint": is_point,
                }))
            })
            .collect()
    };

    /// One shaped landmark, as `Landmarks.shapeLandmarks` writes it.
    #[derive(Deserialize)]
    struct Shaped {
        name: String,
        #[serde(rename = "type")]
        type_: String,
        subtype: String,
        #[serde(rename = "distanceMBits")]
        distance_m: Bits,
        enclosing: bool,
        #[serde(default)]
        inside: bool,
        #[serde(rename = "openingHours")]
        opening_hours: Option<String>,
    }
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<Shaped>,
    }

    let w: Wire = call_json(&serde_json::json!({
        "op": "shapeLandmarks",
        "points": feats(points, true)?,
        "lines": feats(lines, false)?,
    }))?;

    let out: Vec<serde_json::Value> = w
        .value
        .into_iter()
        .map(|m| {
            let mut o = serde_json::Map::new();
            o.insert("name".into(), m.name.into());
            o.insert("type".into(), m.type_.into());
            o.insert("subtype".into(), m.subtype.into());
            // A bit-pattern string, as `DayEntry.parsePoi` reads it (`jBits`);
            // a JSON number fails the fold's decode.
            o.insert(
                "distanceM".into(),
                crate::fold_payload::bits(m.distance_m.0).into(),
            );
            // `enclosing` is always present, as the recorded traces carry it;
            // only `openingHours` is conditional.
            o.insert("enclosing".into(), m.enclosing.into());
            // Inside an open space's outline (`Landmarks.ENCLOSING_OPEN_SPACES`):
            // only when true, so the recorded traces, which never carry it,
            // read the same.
            if m.inside {
                o.insert("inside".into(), true.into());
            }
            if let Some(h) = m.opening_hours {
                o.insert("openingHours".into(), h.into());
            }
            serde_json::Value::Object(o)
        })
        .collect();
    Ok(serde_json::Value::Array(out))
}

/// What one learned place is called, and its kind: `Verified.Geo.FocusMining`.
pub struct MinedCluster {
    pub amenity_label: Option<String>,
    pub amenity_kind: Option<String>,
}

/// One stay's contribution: its window, its resolved local hour, and the
/// venues near it.
#[derive(Clone)]
pub struct MineStay {
    pub start_ts: i64,
    pub end_ts: i64,
    pub local_hour: i64,
    pub duration_sec: i64,
    /// `(dayOfWeek, minuteOfDay)` across the stay, from
    /// `timezone::local_stay_samples`. Lean resolves opening hours over these.
    pub samples: Vec<(u32, u32)>,
    pub landmarks: serde_json::Value,
}

/// Mined stays on the wire `mineCluster` and `learnHabits` both read.
fn mine_stays_json(stays: &[MineStay]) -> Vec<serde_json::Value> {
    stays
        .iter()
        .map(|s| {
            serde_json::json!({
                "startTs": s.start_ts,
                "endTs": s.end_ts,
                "localHour": s.local_hour,
                "durationSec": s.duration_sec,
                "samples": s.samples.iter().map(|(d, m)| vec![*d, *m]).collect::<Vec<_>>(),
                "landmarks": s.landmarks,
            })
        })
        .collect()
}

/// His habits over the stays that teach him (`Verified.Geo.SoftVenue.learn`): the
/// events, each a candidate's posterior share of one stay-hour, which
/// [`priors_apart`] counts for a day.
pub fn learn_habits(stays: &[MineStay]) -> Result<Vec<WirePriorEvent>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Inner,
    }
    #[derive(Deserialize)]
    struct Inner {
        events: Vec<WirePriorEvent>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "learnHabits",
        "stays": mine_stays_json(stays),
    }))?;
    Ok(w.value.events)
}

/// The name the timeline gives most of his time at a place, by the habits `events` hold
/// (`Verified.Geo.FocusMining.mineCluster`); none where that is a street.
pub fn mine_cluster(stays: &[MineStay], events: &[WirePriorEvent]) -> Result<MinedCluster> {
    #[derive(Deserialize)]
    struct Wire {
        value: Inner,
    }
    #[derive(Deserialize)]
    struct Inner {
        #[serde(rename = "amenityLabel")]
        amenity_label: Option<String>,
        #[serde(rename = "amenityKind")]
        amenity_kind: Option<String>,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "mineCluster",
        "stays": mine_stays_json(stays),
        "events": events,
    }))?;
    Ok(MinedCluster {
        amenity_label: w.value.amenity_label,
        amenity_kind: w.value.amenity_kind,
    })
}

/// His visits counted per kind of place, on the wire
/// (`Verified.Geo.VenuePrior.VenuePriors`).
#[derive(Deserialize)]
struct WirePriorsBlob {
    #[serde(rename = "bySubtype")]
    by_subtype: Vec<(String, WirePriorStats)>,
    #[serde(rename = "totalVisitsBits")]
    total_visits_bits: String,
}

/// One unit of mined evidence, as `Verified.Geo.VenuePrior.PriorEvent` spells
/// it. `weight` rides as bits (soft attribution makes it fractional); the rest
/// are integers the shell already holds as integers.
#[derive(Deserialize, Serialize, Clone)]
pub struct WirePriorEvent {
    pub subtype: String,
    #[serde(rename = "startUnix")]
    pub start_unix: i64,
    pub dwell: u32,
    pub hour: u32,
    #[serde(rename = "weightBits")]
    pub weight_bits: String,
}

#[derive(Deserialize)]
struct WirePriorStats {
    visits: String,
    dwell: Vec<String>,
    hours: Vec<String>,
}

/// Bit patterns to JSON numbers: `inputs.venueHabits`.
fn wire_priors_to_json(w: &WirePriorsBlob) -> Result<serde_json::Value> {
    let bits = |s: &str| -> Result<f64> {
        Ok(f64::from_bits(s.parse::<u64>().with_context(|| {
            format!("priors blob: {s:?} is not a bit pattern")
        })?))
    };
    let nums = |xs: &[String]| -> Result<Vec<serde_json::Value>> {
        xs.iter().map(|x| Ok(serde_json::json!(bits(x)?))).collect()
    };
    let table = |t: &[(String, WirePriorStats)]| -> Result<serde_json::Value> {
        let mut m = serde_json::Map::new();
        for (k, s) in t {
            m.insert(
                k.clone(),
                serde_json::json!({
                    "visits": bits(&s.visits)?,
                    "dwell": nums(&s.dwell)?,
                    "hours": nums(&s.hours)?,
                }),
            );
        }
        Ok(serde_json::Value::Object(m))
    };
    Ok(serde_json::json!({
        "bySubtype": table(&w.by_subtype)?,
        "totalVisits": bits(&w.total_visits_bits)?,
    }))
}

/// The stored visits counted for one day, `[from_unix, to_unix)`: those of the days
/// around it, not its own (`Verified.Geo.VenuePrior.priorsApart`).
pub fn priors_apart(
    events: &[WirePriorEvent],
    from_unix: i64,
    to_unix: i64,
) -> Result<serde_json::Value> {
    #[derive(Deserialize)]
    struct Wire {
        value: WirePriorsBlob,
    }
    let w: Wire = call_json(&serde_json::json!({
        "op": "priorsApart",
        "events": events,
        "fromUnix": from_unix,
        "toUnix": to_unix,
    }))?;
    wire_priors_to_json(&w.value)
}

/// A visit of his to a spot: a stop the app read, or as long about one spot in a walk, and the
/// middle of its fixes.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Visit {
    pub start_ts: i64,
    pub end_ts: i64,
    pub lat: f64,
    pub lon: f64,
}

/// A visit on the wire: `[startTs, endTs, latBits, lonBits, fixes, seconds]`.
type WireVisit = (i64, i64, Bits, Bits, i64, i64);

impl From<&Visit> for WireVisit {
    fn from(v: &Visit) -> Self {
        let seconds = v.end_ts - v.start_ts;
        (v.start_ts, v.end_ts, Bits(v.lat), Bits(v.lon), 0, seconds)
    }
}

impl From<WireVisit> for Visit {
    fn from((start_ts, end_ts, lat, lon, _, _): WireVisit) -> Self {
        Self {
            start_ts,
            end_ts,
            lat: lat.0,
            lon: lon.0,
        }
    }
}

fn to_wire(visits: &[Visit]) -> Vec<WireVisit> {
    visits.iter().map(WireVisit::from).collect()
}

fn of_wire(visits: Vec<WireVisit>) -> Vec<Visit> {
    visits.into_iter().map(Visit::from).collect()
}

/// A spot of one relearning: its own type, so it cannot be passed for a place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpotId(pub i64);

/// His visits at one spot.
pub struct Spot {
    pub id: SpotId,
    pub visits: Vec<Visit>,
    /// `Home` or `Work`, where it is one of theirs.
    pub intent: Option<String>,
    /// Not looked up on the map and teaching no habit: Home, Work, and where he sleeps.
    pub private: bool,
}

/// The `focus` mode's answer: the first half of the weekly relearning.
pub struct Spots {
    pub spots: Vec<Spot>,
    /// The stays in the raw fixes that teach a habit.
    pub habit_stays: Vec<Visit>,
}

/// What the relearning reads.
pub struct FocusInput<'a> {
    pub points: &'a [(i64, f64, f64, Option<f64>)],
    /// What the app read over those points.
    pub read: &'a crate::learned_places::Stretches,
    /// The visits stored from before them.
    pub kept: &'a [Visit],
    pub sleep_windows: &'a [[i64; 2]],
    /// The habits are learned from the fixes since.
    pub habits_from: i64,
}

/// A history's fixes, as `[ts, latBits, lonBits, accuracyBits|null]`. Written one by one: half a
/// year of them as a tree of values is hundreds of megabytes.
struct Fixes<'a>(&'a [(i64, f64, f64, Option<f64>)]);

impl Serialize for Fixes<'_> {
    fn serialize<S: serde::Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
        s.collect_seq(
            self.0
                .iter()
                .map(|(ts, lat, lon, acc)| (ts, Bits(*lat), Bits(*lon), acc.map(Bits))),
        )
    }
}

/// The spots of his visits: the `focus` serve mode.
pub fn focus_spots(input: &FocusInput) -> Result<Spots> {
    #[derive(Deserialize)]
    struct WireSpot {
        id: SpotId,
        visits: Vec<WireVisit>,
        intent: Option<String>,
        private: bool,
    }
    #[derive(Deserialize)]
    struct Wire {
        #[serde(rename = "habitStays")]
        habit_stays: Vec<WireVisit>,
        spots: Vec<WireSpot>,
    }
    #[derive(Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Ask<'a> {
        mode: &'static str,
        points: Fixes<'a>,
        stops: &'a [(i64, i64)],
        walks: &'a [(i64, i64)],
        kept: Vec<WireVisit>,
        sleep_windows: &'a [[i64; 2]],
        habits_from: i64,
    }
    let req = serde_json::to_string(&Ask {
        mode: "focus",
        points: Fixes(input.points),
        stops: &input.read.stops,
        walks: &input.read.walks,
        kept: to_wire(input.kept),
        sleep_windows: input.sleep_windows,
        habits_from: input.habits_from,
    })?;
    let w: Wire = decode_serve(&serve(&req)?, "focus")?;
    Ok(Spots {
        spots: w
            .spots
            .into_iter()
            .map(|s| Spot {
                id: s.id,
                visits: of_wire(s.visits),
                intent: s.intent,
                private: s.private,
            })
            .collect(),
        habit_stays: of_wire(w.habit_stays),
    })
}

/// A place as the relearning makes it of its spots.
pub struct LearnedPlace {
    /// Its spots, the one that leads it first.
    pub spots: Vec<SpotId>,
    pub lat: f64,
    pub lon: f64,
    pub visits: Vec<Visit>,
    pub dwell_sec: i64,
    pub unique_days: i64,
    pub hour_profile: String,
    pub sleep_hours: f64,
    pub display_name: Option<String>,
    /// The row it goes on from, if any.
    pub old_id: Option<PlaceId>,
}

/// The `focusplaces` mode's answer.
pub struct LearnedPlaces {
    pub places: Vec<LearnedPlace>,
    /// Rows no place goes on from.
    pub gone: Vec<PlaceId>,
}

/// The spots joined into places by what each goes by (`names`, by spot id), and which of the
/// `old` places (`[id, latBits, lonBits, firstSeenTs]`) each goes on from; what each is to him
/// (`display_name`) at `as_of`.
pub fn focus_join(
    spots: &[Spot],
    names: &[(SpotId, String)],
    sleep_windows: &[[i64; 2]],
    old: &[serde_json::Value],
    as_of: i64,
) -> Result<LearnedPlaces> {
    #[derive(Deserialize)]
    struct WirePlace {
        spots: Vec<SpotId>,
        lat: Bits,
        lon: Bits,
        visits: Vec<WireVisit>,
        dwell: i64,
        #[serde(rename = "uniqueDays")]
        unique_days: i64,
        profile: String,
        #[serde(rename = "sleepH")]
        sleep_h: Bits,
        #[serde(rename = "displayName")]
        display_name: Option<String>,
    }
    #[derive(Deserialize)]
    struct WireIdentity {
        assignments: Vec<Option<PlaceId>>,
        deleted: Vec<PlaceId>,
    }
    #[derive(Deserialize)]
    struct Wire {
        places: Vec<WirePlace>,
        identity: WireIdentity,
    }
    let req = serde_json::json!({
        "mode": "focusplaces",
        "spots": spots.iter().map(|s| serde_json::json!({
            "id": s.id,
            "visits": to_wire(&s.visits),
        })).collect::<Vec<_>>(),
        "names": names,
        "sleepWindows": sleep_windows,
        "old": old,
        "asOf": as_of,
    });
    let w: Wire = decode_serve(&serve(&serde_json::to_string(&req)?)?, "focusplaces")?;
    // One assignment per place, or a place goes on from another's row.
    anyhow::ensure!(
        w.identity.assignments.len() == w.places.len(),
        "focusplaces returned {} identity assignment(s) for {} place(s)",
        w.identity.assignments.len(),
        w.places.len()
    );
    Ok(LearnedPlaces {
        places: w
            .places
            .into_iter()
            .zip(w.identity.assignments)
            .map(|(p, old_id)| LearnedPlace {
                spots: p.spots,
                lat: p.lat.0,
                lon: p.lon.0,
                visits: of_wire(p.visits),
                dwell_sec: p.dwell,
                unique_days: p.unique_days,
                hour_profile: p.profile,
                sleep_hours: p.sleep_h.0,
                display_name: p.display_name,
                old_id,
            })
            .collect(),
        gone: w.identity.deleted,
    })
}

/// A place as one day is read with it.
pub struct PlaceAround {
    pub id: PlaceId,
    /// What it was to him around that day: `Home`, `Work`, `Stay`.
    pub display_name: Option<String>,
    pub lat: f64,
    pub lon: f64,
    pub visits: i64,
    pub unique_days: i64,
    pub dwell_sec: i64,
    /// Of stays that reach into the night.
    pub sleep_hours: f64,
    pub hour_profile: String,
}

/// The places a day `[from_unix, to_unix)` is read with, of his visits with the place of each:
/// those of the half year either side of it, its own left out, or on a lone day all others
/// (`Verified.Geo.FocusPlaces.placesAround`). `now` is what the places are to him today, by id:
/// Home and Work, where that half year has none.
pub fn places_around(
    visits: &[(PlaceId, Visit)],
    from_unix: i64,
    to_unix: i64,
    now: &[(PlaceId, String)],
) -> Result<Vec<PlaceAround>> {
    #[derive(Deserialize)]
    struct WirePlace {
        id: PlaceId,
        #[serde(rename = "displayName")]
        display_name: Option<String>,
        lat: Bits,
        lon: Bits,
        visits: i64,
        #[serde(rename = "uniqueDays")]
        unique_days: i64,
        dwell: i64,
        #[serde(rename = "sleepH")]
        sleep_h: Bits,
        profile: String,
    }
    #[derive(Deserialize)]
    struct Wire {
        places: Vec<WirePlace>,
    }
    let req = serde_json::json!({
        "mode": "placesaround",
        "visits": visits
            .iter()
            .map(|(id, v)| (id, v.start_ts, v.end_ts, Bits(v.lat), Bits(v.lon)))
            .collect::<Vec<_>>(),
        "fromUnix": from_unix,
        "toUnix": to_unix,
        "now": now,
    });
    let w: Wire = decode_serve(&serve(&serde_json::to_string(&req)?)?, "placesaround")?;
    Ok(w.places
        .into_iter()
        .map(|p| PlaceAround {
            id: p.id,
            display_name: p.display_name,
            lat: p.lat.0,
            lon: p.lon.0,
            visits: p.visits,
            unique_days: p.unique_days,
            dwell_sec: p.dwell,
            sleep_hours: p.sleep_h.0,
            hour_profile: p.profile,
        })
        .collect())
}

/// One train leg snapped onto its rail corridor (`Verified.Geo.RailSnap`, which
/// builds the graph from the raw ways). `on_line` routes over only the named
/// line's ways; the corridor form declines below 12 fixes. `Ok(None)` means
/// leave it raw.
pub fn rail_snap(
    way_name: &str,
    start_ts: f64,
    end_ts: f64,
    lines: &[serde_json::Value],
    stations: &[serde_json::Value],
    fixes: &[(f64, f64)],
    on_line: bool,
) -> Result<Option<Vec<serde_json::Value>>> {
    let req = serde_json::json!({
        "mode": "railsnap",
        "segment": {
            "startTsBits": crate::fold_payload::bits(start_ts),
            "endTsBits": crate::fold_payload::bits(end_ts),
            "wayName": way_name,
        },
        "lines": lines,
        "stations": stations,
        "fixes": fixes.iter().map(|(la, lo)| serde_json::json!([
            crate::fold_payload::bits(*la), crate::fold_payload::bits(*lo)
        ])).collect::<Vec<_>>(),
        "onLine": on_line,
    });
    let out = serve(&serde_json::to_string(&req)?)?;
    let v: serde_json::Value = serde_json::from_str(&out).context("railsnap answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("railsnap: {e}");
    }
    // `path: null` is a refusal, a normal answer (unresolved stations, a thin
    // cloud); an `error` is a malformed request.
    let Some(path) = v.get("path").filter(|p| !p.is_null()) else {
        return Ok(None);
    };
    // Emitted as `[latBits, lonBits, tsBits]`; the cache stores `{lat, lon}`.
    let geom = path_lat_lon(path, "railsnap")?;
    Ok(if geom.is_empty() { None } else { Some(geom) })
}

/// A route's track by likelihood (`Verified.Geo.RailMatch.matchRoute`).
pub struct RailMatch {
    /// The ride it comes from, by its place among the route's rides, and its
    /// `{lat, lon}` path, as `rail_route_cache` stores it.
    pub matched: Option<(usize, Vec<serde_json::Value>)>,
    /// Why each fuller ride was not matched whole (too few fixes, no rails near
    /// them, a hole in the network), or why the label can have no track.
    pub refused: Vec<String>,
}

/// The track kept under the label `key`: its fullest ride the rail network
/// carries whole, each ride's fixes in time order, drawn from station to
/// station.
pub fn rail_match(
    key: &str,
    lines: &[serde_json::Value],
    stations: &[serde_json::Value],
    rides: &[Vec<crate::head::Fix>],
) -> Result<RailMatch> {
    let ride = |r: &Vec<crate::head::Fix>| -> Vec<serde_json::Value> {
        r.iter()
            .map(|f| {
                serde_json::json!([
                    crate::fold_payload::bits(f.lat),
                    crate::fold_payload::bits(f.lon),
                    crate::fold_payload::bits(f.ts as f64)
                ])
            })
            .collect()
    };
    let req = serde_json::json!({
        "mode": "railmatch",
        "key": key,
        "ways": lines,
        "stations": stations,
        "rides": rides.iter().map(ride).collect::<Vec<_>>(),
    });
    let out = serve(&serde_json::to_string(&req)?)?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("railmatch answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("railmatch: {e}");
    }
    let refused = v
        .get("refused")
        .and_then(serde_json::Value::as_array)
        .and_then(|rs| {
            rs.iter()
                .map(|r| Some(r.as_str()?.to_string()))
                .collect::<Option<Vec<_>>>()
        })
        .context("railmatch: an answer without its refusals")?;
    let matched = match v.get("path").filter(|p| !p.is_null()) {
        None => None,
        Some(path) => {
            let ride = v
                .get("ride")
                .and_then(serde_json::Value::as_u64)
                .context("railmatch: a path without its ride")?;
            Some((usize::try_from(ride)?, path_lat_lon(path, "railmatch")?))
        }
    };
    Ok(RailMatch { matched, refused })
}

/// One day's HSMM decode, as segments: the `assemblesegments` mode. The model
/// is built in Lean from raw `edges`/`nodes`/`obs`/`places`, and the state
/// table never crosses: grouping into segments happens there.
///
/// `Ok(None)` is the degenerate case Lean reports (no viable path), an answer
/// distinct from an error.
// dev-lint: allow-test-only the decode by itself, which a stored day is written from with more beside it
pub fn assemble_segments(input: &impl Serialize) -> Result<Option<serde_json::Value>> {
    Ok(assemble_response(input)?.map(|v| v["segments"].clone()))
}

/// The whole `assemblesegments` answer — `segments`, `best`,
/// `longestJourneyMin` — or `None` when the decode is degenerate. The decode
/// corpus reads the longest journey against the journey bound.
pub fn assemble_response(input: &impl Serialize) -> Result<Option<serde_json::Value>> {
    #[derive(Serialize)]
    struct Asked<'a, T> {
        #[serde(flatten)]
        day: &'a T,
        mode: &'static str,
    }
    let out = serve(&serde_json::to_string(&Asked {
        day: input,
        mode: "assemblesegments",
    })?)?;
    let v: serde_json::Value =
        serde_json::from_str(&out).context("assemblesegments answer is not JSON")?;
    if let Some(e) = v.get("error") {
        anyhow::bail!("assemblesegments: {e}");
    }
    if v.get("degenerate").and_then(serde_json::Value::as_bool) == Some(true) {
        return Ok(None);
    }
    v.get("segments")
        .context("assemblesegments answer has no `segments`")?;
    Ok(Some(v))
}

// ---------------------------------------------------------------------------
// The decoder's place/line hard constraint.

/// `Verified.Hsmm.Assemble.KNOWN_LINES`: the train lines the state space is
/// built from. Asked, not restated, so the shell resolves stations for exactly
/// the lines the model has states for.
pub fn known_lines() -> Result<Vec<String>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<String>,
    }
    let raw = serve(&serde_json::json!({ "mode": "knownlines" }).to_string())?;
    let w: Wire = decode_serve(&raw, "knownlines")?;
    Ok(w.value)
}

/// `Verified.Hsmm.PlaceNearLine.buildPlaceNearLine`: the `"{placeId}|{line}"`
/// keys the transition matrix hard-zeroes. `lines` pairs a line with its
/// stations as `[latBits, lonBits]`; the 400 m rule is Lean's.
///
/// An empty set is not neutral: it removes every hard zero, permitting
/// impossible boardings while still producing a plausible timeline.
pub fn place_near_line(
    places: &[(i64, f64, f64)],
    lines: &[(String, Vec<(f64, f64)>)],
) -> Result<Vec<String>> {
    #[derive(Deserialize)]
    struct Wire {
        value: Vec<String>,
    }
    let b = crate::fold_payload::bits;
    let places: Vec<serde_json::Value> = places
        .iter()
        .map(|(id, lat, lon)| serde_json::json!([id, b(*lat), b(*lon)]))
        .collect();
    let lines: Vec<serde_json::Value> = lines
        .iter()
        .map(|(name, stations)| {
            serde_json::json!([
                name,
                stations
                    .iter()
                    .map(|(lat, lon)| serde_json::json!([b(*lat), b(*lon)]))
                    .collect::<Vec<_>>()
            ])
        })
        .collect();
    let raw = serve(
        &serde_json::json!({ "mode": "placenearline", "places": places, "lines": lines })
            .to_string(),
    )?;
    let w: Wire = decode_serve(&raw, "placenearline")?;
    Ok(w.value)
}

/// One fix as the HSMM sees it, on the wire as `[ts, latBits, lonBits, speedBits]`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GpsFix {
    pub ts: i64,
    pub lat: f64,
    pub lon: f64,
    pub speed_kmh: f64,
    /// The fix's reported horizontal accuracy in metres, when the capture
    /// carries it.
    pub accuracy_m: Option<f64>,
}

/// `Verified.Hsmm.GpsOutliers.dropGpsOutliers`: the physically impossible fixes,
/// removed before anything looks at the day. It runs before both halves of the
/// decode, so the tensor and the rail/road distances describe the same fixes.
pub fn drop_gps_outliers(points: &[GpsFix]) -> Result<Vec<GpsFix>> {
    #[derive(Deserialize)]
    struct Wire {
        pts: Vec<(i64, Bits, Bits, Bits)>,
    }
    let pts: Vec<serde_json::Value> = points
        .iter()
        .map(|p| {
            serde_json::json!([
                p.ts,
                crate::fold_payload::bits(p.lat),
                crate::fold_payload::bits(p.lon),
                crate::fold_payload::bits(p.speed_kmh)
            ])
        })
        .collect();
    let raw = serve(&serde_json::json!({ "mode": "gpsoutliers", "pts": pts }).to_string())?;
    let w: Wire = decode_serve(&raw, "gpsoutliers")?;
    // The wire carries what the filter reads; the accuracy rides back by ts.
    let accuracy: std::collections::HashMap<i64, f64> = points
        .iter()
        .filter_map(|p| Some((p.ts, p.accuracy_m?)))
        .collect();
    Ok(w.pts
        .into_iter()
        .map(|(ts, lat, lon, speed)| GpsFix {
            ts,
            lat: lat.0,
            lon: lon.0,
            speed_kmh: speed.0,
            accuracy_m: accuracy.get(&ts).copied(),
        })
        .collect())
}

// ---------------------------------------------------------------------------
// Per-minute rail/road proximity: two calls because the middle is an OSM
// lookup. Every decision is `Verified.Hsmm.RailRoadProximity`'s; this side runs
// `nearby_ways` and carries bytes.

/// One location the shell must ask OSM about. Its bit patterns are its
/// identity (Lean joins on them) and go back exactly as they came.
#[derive(Debug, Clone)]
pub struct ProximityQuery {
    lat: Bits,
    lon: Bits,
}

impl ProximityQuery {
    pub fn lat(&self) -> f64 {
        self.lat.0
    }
    pub fn lon(&self) -> f64 {
        self.lon.0
    }
}

/// The minutes of a day that had a fix, and the distinct locations they reduce
/// to. `minutes` is opaque — hand it back to [`proximity_table`] untouched.
#[derive(Debug, Clone)]
pub struct ProximityPlan {
    pub minutes: serde_json::Value,
    pub queries: Vec<ProximityQuery>,
}

/// `Verified.Hsmm.RailRoadProximity.minuteMedians` + `distinctQueryPoints`.
///
/// `points` are `(ts, lat, lon)`; the speed a `GpsPoint` also carries plays no
/// part in bucketing or in the median, so it is not sent.
pub fn proximity_queries(
    start_utc: i64,
    end_utc: i64,
    points: &[(i64, f64, f64)],
) -> Result<ProximityPlan> {
    #[derive(Deserialize)]
    struct Wire {
        minutes: serde_json::Value,
        queries: Vec<(Bits, Bits)>,
    }
    let pts: Vec<serde_json::Value> = points
        .iter()
        .map(|(ts, lat, lon)| {
            serde_json::json!([
                ts,
                crate::fold_payload::bits(*lat),
                crate::fold_payload::bits(*lon)
            ])
        })
        .collect();
    let raw = serve(
        &serde_json::json!({
            "mode": "proximityqueries",
            "startUtc": start_utc,
            "endUtc": end_utc,
            "pts": pts,
        })
        .to_string(),
    )?;
    let w: Wire = decode_serve(&raw, "proximityqueries")?;
    let queries = w
        .queries
        .into_iter()
        .map(|(lat, lon)| ProximityQuery { lat, lon })
        .collect();
    Ok(ProximityPlan {
        minutes: w.minutes,
        queries,
    })
}

/// One answered query: the location as [`ProximityQuery`] spelled it, and the
/// `nearbyWays` rows there. A declined query has no answer at all: an empty
/// `ways` would claim "nothing within 300 m".
#[derive(Debug, Clone)]
pub struct ProximityAnswer {
    query: ProximityQuery,
    ways: Vec<serde_json::Value>,
}

impl ProximityAnswer {
    pub fn new(query: &ProximityQuery, ways: Vec<serde_json::Value>) -> Self {
        Self {
            query: query.clone(),
            ways,
        }
    }
}

/// The sparse `[minuteTs, road, rail]` table `assemblesegments` reads, plus the
/// count of fix-bearing minutes no answer covered. Opaque here: it goes into
/// the request unread, and only Lean compares the numbers.
pub fn proximity_table(
    minutes: &serde_json::Value,
    answers: &[ProximityAnswer],
) -> Result<(serde_json::Value, usize)> {
    #[derive(Deserialize)]
    struct Wire {
        proximity: serde_json::Value,
        unanswered: usize,
    }
    // The hour on the clock where he was, minute by minute: a road's limit may
    // turn on it, and the day's own zone is home's.
    let bits = |v: &str| v.parse::<u64>().map(f64::from_bits);
    let hours = Vec::<(i64, String, String)>::deserialize(minutes)
        .context("proximity minutes are [ts, latBits, lonBits]")?
        .iter()
        .map(|(ts, lat, lon)| {
            crate::tz_lookup::shared()
                .zone(bits(lat)?, bits(lon)?)
                .map(|tz| crate::timezone::local_hour_of(*ts, &tz))
                .transpose()
        })
        .collect::<Result<Vec<Option<u32>>>>()?;
    let answers: Vec<serde_json::Value> = answers
        .iter()
        .map(|a| {
            serde_json::json!({
                "lat": crate::fold_payload::bits(a.query.lat.0),
                "lon": crate::fold_payload::bits(a.query.lon.0),
                "ways": a.ways,
            })
        })
        .collect();
    let raw = serve(
        &serde_json::json!({
            "mode": "proximitytable",
            "minutes": minutes,
            "answers": answers,
            "hours": hours,
        })
        .to_string(),
    )?;
    let w: Wire = decode_serve(&raw, "proximitytable")?;
    Ok((w.proximity, w.unanswered))
}

/// A `serve` reply, with Lean's `{"error": …}` surfaced as one.
fn decode_serve<T: for<'de> Deserialize<'de>>(raw: &str, what: &str) -> Result<T> {
    let v: serde_json::Value =
        serde_json::from_str(raw).with_context(|| format!("{what} answer is not JSON"))?;
    if let Some(e) = v.get("error").and_then(serde_json::Value::as_str) {
        anyhow::bail!("{what}: {e}");
    }
    serde_json::from_value(v).with_context(|| format!("decoding {what}: {raw}"))
}

/// A list of JSON values kept as their text. The rail map of a day across a
/// country is 40 MB of it, and ten times that as a tree of `Value`s.
pub type Texts = Vec<Box<RawValue>>;

/// The day's rail map as `buildWireGraph` answers it and the assemble modes
/// read it; nothing on this side looks inside.
#[derive(Serialize, Deserialize)]
pub struct WireGraph {
    pub edges: Texts,
    pub nodes: Texts,
}

/// Raw OSM rows → the [`WireGraph`], via
/// `Verified.Hsmm.RouteGraph.buildWireGraph`. Every decision (line memberships,
/// junction fusion, the 150 m station merge) is Lean's; this side parses WKT.
pub fn build_wire_graph<T: Serialize>(ways: &[T], stops: &[T]) -> Result<WireGraph> {
    #[derive(Serialize)]
    struct Op<'a, T> {
        op: &'static str,
        ways: &'a [T],
        stops: &'a [T],
    }
    call_json(&Op {
        op: "buildWireGraph",
        ways,
        stops,
    })
}

/// A day's decode request, its rail map as text beside the rest.
#[derive(Serialize)]
pub struct DecodeRequest {
    #[serde(flatten)]
    pub day: Value,
    #[serde(flatten)]
    pub graph: WireGraph,
    /// Every station point: the nodes hold only the stations a way ends near,
    /// and a ride is named on a graph with all of them.
    pub stops: Texts,
}

// ---------------------------------------------------------------------------
// The two route mirrors. Every decision (region, tiles, which
// relations survive, whether a run may write) is `Verified.Geo.Osm*`'s; these
// wrappers move bytes.

/// One tile of the mirror's grid, as Lean computed it.
#[derive(Debug, Clone)]
pub struct MirrorTile {
    pub min_lat: f64,
    pub max_lat: f64,
    pub min_lon: f64,
    pub max_lon: f64,
}

/// The mirror's plan: where the user lives, and the tiles to ask about.
#[derive(Debug, Clone)]
pub struct MirrorPlan {
    pub bbox: MirrorTile,
    pub tiles: Vec<MirrorTile>,
    /// How many metropolitan regions the focus places fell into. Reported so a
    /// run says which of them it chose to mirror.
    pub region_count: i64,
    pub place_count: i64,
}

/// The tile key: the south-west corner to 4 decimal places, stored on every row
/// the tile produced so a partial run replaces only the tiles that answered.
/// ⚠ Changing the precision orphans every existing row.
pub fn tile_key(t: &MirrorTile) -> String {
    format!("{:.4},{:.4}", t.min_lat, t.min_lon)
}

fn tile_from(v: &serde_json::Value) -> Result<MirrorTile> {
    let g = |k: &str| -> Result<f64> {
        let s = v
            .get(k)
            .and_then(|x| x.as_str())
            .with_context(|| format!("a tile has no {k}"))?;
        Ok(f64::from_bits(s.parse::<u64>().with_context(|| {
            format!("a tile's {k} is {s:?}, not a bit pattern")
        })?))
    };
    Ok(MirrorTile {
        min_lat: g("minLat")?,
        max_lat: g("maxLat")?,
        min_lon: g("minLon")?,
        max_lon: g("maxLon")?,
    })
}

/// Cluster the recent focus places, take the home metro, and tile it.
///
/// `None` when there are no places to bound — "nothing to mirror", which the
/// crons treat as a clean exit rather than an error.
pub fn mirror_region(
    points: &[(f64, f64)],
    max_gap_km: f64,
    max_cell_deg: f64,
    margin_m: f64,
) -> Result<Option<MirrorPlan>> {
    let pts: Vec<Vec<String>> = points
        .iter()
        .map(|(lat, lon)| vec![lat.to_bits().to_string(), lon.to_bits().to_string()])
        .collect();
    let v: serde_json::Value = call_json(&serde_json::json!({
        "op": "mirrorRegion",
        "points": pts,
        "maxGapKmBits": max_gap_km.to_bits().to_string(),
        "maxCellDegBits": max_cell_deg.to_bits().to_string(),
        "marginMBits": margin_m.to_bits().to_string(),
    }))?;
    let val = v.get("value").context("mirrorRegion returned no value")?;
    if val.is_null() {
        return Ok(None);
    }
    let tiles = val
        .get("tiles")
        .and_then(|t| t.as_array())
        .context("mirrorRegion returned no tiles")?
        .iter()
        .map(tile_from)
        .collect::<Result<Vec<_>>>()?;
    Ok(Some(MirrorPlan {
        bbox: tile_from(val.get("bbox").context("mirrorRegion returned no bbox")?)?,
        tiles,
        region_count: val.get("regionCount").and_then(|x| x.as_i64()).unwrap_or(0),
        place_count: val.get("placeCount").and_then(|x| x.as_i64()).unwrap_or(0),
    }))
}

/// A stop, as Lean resolved it. `seq` is the position in the route direction.
#[derive(Debug, Clone, Serialize)]
pub struct RouteStop {
    // Declaration order is the serialised order of `stops_json`: `name, lat,
    // lon, seq`.
    pub name: Option<String>,
    pub lat: f64,
    pub lon: f64,
    pub seq: i64,
}

/// One extracted relation. The rail and bus arms differ in which of `line_ref` /
/// `route_ref` may be absent; see the Lean modules.
#[derive(Debug, Clone)]
pub struct ExtractedRoute {
    pub osm_relation_id: crate::osm_mirror::OsmId,
    /// Rail only: subway | train | light_rail | tram.
    pub route_type: Option<String>,
    /// `ref` — required for bus, optional for rail.
    pub route_ref: Option<String>,
    pub route_name: Option<String>,
    pub stops: Vec<RouteStop>,
}

/// Parse one tile's answer and keep the relations worth mirroring.
/// The raw body goes to Lean, which owns what an element is.
pub fn extract_routes(mode: &str, body: &str) -> Result<Vec<ExtractedRoute>> {
    let elements = crate::overpass::elements(body)?;
    let v: serde_json::Value = call_json(&serde_json::json!({
        "op": "extractRoutes",
        "mode": mode,
        "elements": elements,
    }))?;
    let arr = v
        .get("value")
        .and_then(|x| x.as_array())
        .context("extractRoutes returned no array")?;
    arr.iter()
        .map(|r| {
            let stops = r
                .get("stops")
                .and_then(|s| s.as_array())
                .context("a route has no stops")?
                .iter()
                .map(|s| {
                    let f = |k: &str| -> Result<f64> {
                        let t = s
                            .get(k)
                            .and_then(|x| x.as_str())
                            .with_context(|| format!("a stop has no {k}"))?;
                        Ok(f64::from_bits(t.parse::<u64>().with_context(|| {
                            format!("a stop's {k} is {t:?}, not a bit pattern")
                        })?))
                    };
                    Ok(RouteStop {
                        name: s.get("name").and_then(|x| x.as_str()).map(str::to_string),
                        lat: f("lat")?,
                        lon: f("lon")?,
                        seq: s.get("seq").and_then(|x| x.as_i64()).unwrap_or(0),
                    })
                })
                .collect::<Result<Vec<_>>>()?;
            Ok(ExtractedRoute {
                osm_relation_id: r
                    .get("osmRelationId")
                    .and_then(|x| x.as_i64())
                    .map(crate::osm_mirror::OsmId)
                    .context("a route has no osmRelationId")?,
                route_type: r
                    .get("routeType")
                    .and_then(|x| x.as_str())
                    .map(str::to_string),
                route_ref: r
                    .get("routeRef")
                    .or_else(|| r.get("lineRef"))
                    .and_then(|x| x.as_str())
                    .map(str::to_string),
                route_name: r
                    .get("routeName")
                    .or_else(|| r.get("lineName"))
                    .and_then(|x| x.as_str())
                    .map(str::to_string),
                stops,
            })
        })
        .collect()
}

/// Is too much of a route mirror's area stale? `None` when it is fresh enough;
/// otherwise the sentence the run fails with (`Verified.Geo.OsmMirrorRefresh`).
///
/// `stale_tiles` of `tiles_total` planned tiles have not answered in
/// `stale_days` days; `existing` is the cache's row count.
pub fn mirror_staleness(
    existing: i64,
    stale_tiles: usize,
    tiles_total: usize,
    stale_days: i64,
) -> Result<Option<String>> {
    let v: serde_json::Value = call_json(&serde_json::json!({
        "op": "mirrorStaleness",
        "existing": existing,
        "staleTiles": stale_tiles,
        "tilesTotal": tiles_total,
        "staleDays": stale_days,
    }))?;
    let val = v
        .get("value")
        .context("mirrorStaleness returned no value")?;
    Ok(val
        .get("refusal")
        .and_then(|x| x.as_str())
        .map(str::to_string))
}
