//! `/internal/v1/*`: what other services read from health, in the types
//! `health-api` shares with them. A caller's token names it (the config's
//! caller table); `Verified.InternalAccess` says which endpoints it may read,
//! and it reads only its configured user's data.

use std::marker::PhantomData;

use axum::Json;
use axum::extract::{FromRequestParts, Query, State};
use axum::http::request::Parts;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use health_api::v1::{
    CurrentPlace, Journeys, JourneysQuery, Place, Position, Recovery, RecoveryRange, Stat,
    TOKEN_HEADER,
};
use serde_json::json;

use crate::config::{Caller, Service};
use crate::lean;
use crate::routes::internal::{load_places, load_recovery, presence_places};
use crate::state::AppState;

/// An endpoint, by the name `Verified.InternalAccess` gives it.
pub trait Endpoint {
    const NAME: &'static str;
}

/// The owner's newest fix in `motion_log`, which the OwnTracks proxy writes
/// as each passes.
async fn newest_fix(st: &AppState, user: &str) -> anyhow::Result<Option<FixRow>> {
    // `ts` is INT UNSIGNED: decoded as u32, as sqlx refuses i64 for it.
    Ok(sqlx::query_as(
        "SELECT ts, lat, lon, acc FROM motion_log WHERE user_id = ? ORDER BY ts DESC LIMIT 1",
    )
    .bind(user)
    .fetch_optional(&st.pool)
    .await?)
}

/// `GET /internal/v1/position`.
pub struct PositionRead;
impl Endpoint for PositionRead {
    const NAME: &'static str = "position";
}

/// `GET /internal/v1/journeys`.
pub struct JourneysRead;
impl Endpoint for JourneysRead {
    const NAME: &'static str = "journeys";
}

/// `GET /internal/v1/places`.
pub struct PlacesRead;
impl Endpoint for PlacesRead {
    const NAME: &'static str = "places";
}

/// `GET /internal/v1/place/current`.
pub struct PlaceNowRead;
impl Endpoint for PlaceNowRead {
    const NAME: &'static str = "placeNow";
}

/// `GET /internal/v1/recovery`.
pub struct RecoveryRead;
impl Endpoint for RecoveryRead {
    const NAME: &'static str = "recovery";
}

/// `GET /internal/v1/recovery/history`.
pub struct RecoveryHistoryRead;
impl Endpoint for RecoveryHistoryRead {
    const NAME: &'static str = "recoveryHistory";
}

fn service_name(s: Service) -> &'static str {
    match s {
        Service::Travel => "travel",
        Service::Coach => "coach",
    }
}

fn refuse(status: StatusCode, msg: &str) -> Response {
    (status, Json(json!({ "error": msg }))).into_response()
}

fn oops(e: &anyhow::Error, what: &str) -> Response {
    tracing::error!(error = %format!("{e:#}"), "{what}");
    refuse(StatusCode::INTERNAL_SERVER_ERROR, "internal")
}

/// The caller whose token this is. ⚠ Constant-time, length first, and every
/// row is compared, so the time taken says nothing about which one matched.
fn caller<'a>(st: &'a AppState, headers: &HeaderMap) -> Option<&'a Caller> {
    use subtle::ConstantTimeEq;
    let given = headers.get(TOKEN_HEADER)?.to_str().ok()?;
    st.cfg.callers.iter().fold(None, |found, c| {
        let same =
            c.token.len() == given.len() && bool::from(c.token.as_bytes().ct_eq(given.as_bytes()));
        if same { Some(c) } else { found }
    })
}

/// A caller admitted to `E`: its token names it (else 401) and
/// `Verified.InternalAccess` gives it `E` (else 403). Refuses before the
/// handler runs.
pub struct Admitted<E>(pub Caller, PhantomData<E>);

impl<E: Endpoint> FromRequestParts<AppState> for Admitted<E> {
    type Rejection = Response;

    async fn from_request_parts(parts: &mut Parts, st: &AppState) -> Result<Self, Response> {
        let Some(c) = caller(st, &parts.headers) else {
            return Err(refuse(StatusCode::UNAUTHORIZED, "unauthorized"));
        };
        match lean::internal_may(service_name(c.service), E::NAME) {
            Ok(true) => Ok(Admitted(c.clone(), PhantomData)),
            Ok(false) => Err(refuse(StatusCode::FORBIDDEN, "not for this caller")),
            Err(e) => Err(oops(&e, "internal v1: access rule failed")),
        }
    }
}

/// `motion_log`: ts, lat, lon, acc.
type FixRow = (u32, f64, f64, Option<i16>);

/// `GET /internal/v1/position` → the owner's newest fix, or `null`. The
/// OwnTracks proxy keeps every fix in `motion_log` as it passes.
pub async fn position(
    State(st): State<AppState>,
    Admitted(c, _): Admitted<PositionRead>,
) -> Response {
    let row = newest_fix(&st, &c.user).await;
    match row {
        Ok(fix) => Json(fix.map(|(ts, lat, lon, acc)| Position {
            lat,
            lon,
            accuracy_m: acc.map(f64::from),
            taken_at: i64::from(ts),
        }))
        .into_response(),
        Err(e) => oops(&e, "internal v1: reading the newest fix failed"),
    }
}

/// `GET /internal/v1/journeys?fromLat=…&fromLon=…&toLat=…&toLon=…&days=…`
pub async fn journeys(
    State(st): State<AppState>,
    Admitted(c, _): Admitted<JourneysRead>,
    Query(q): Query<JourneysQuery>,
) -> Response {
    match journeys_run(&st, &c.user, &q).await {
        Ok(j) => Json(j).into_response(),
        Err(e) => oops(&e, "internal v1: journeys failed"),
    }
}

async fn journeys_run(st: &AppState, user: &str, q: &JourneysQuery) -> anyhow::Result<Journeys> {
    let days = lean::journeys_window(q.days)?;
    let places = presence_places(st, user).await?;
    let from = lean::pick_current_place(q.from_lat, q.from_lon, &places)?;
    let to = lean::pick_current_place(q.to_lat, q.to_lon, &places)?;
    let (Some(from), Some(to)) = (&from, &to) else {
        return Ok(Journeys {
            from_known: from.is_some(),
            to_known: to.is_some(),
            days,
            n: 0,
            access: None,
            walking: None,
            by_first_line: Vec::new(),
        });
    };
    let rows: Vec<String> = sqlx::query_scalar(
        "SELECT segments_json FROM decoded_days \
         WHERE user_id = ? AND date >= CURDATE() - INTERVAL ? DAY ORDER BY date",
    )
    .bind(user)
    .bind(days)
    .fetch_all(&st.pool)
    .await?;
    let decoded: Vec<serde_json::Value> = rows
        .iter()
        .map(|r| serde_json::from_str(r))
        .collect::<Result<_, _>>()?;
    let s = lean::journeys(from.id, to.id, &decoded)?;
    Ok(Journeys {
        from_known: true,
        to_known: true,
        days,
        n: s.n,
        access: s.access,
        walking: s.walking,
        by_first_line: s.by_first_line,
    })
}

/// `GET /internal/v1/places` → the owner's mined places, for a picker.
pub async fn places(State(st): State<AppState>, Admitted(c, _): Admitted<PlacesRead>) -> Response {
    match places_run(&st, &c.user).await {
        Ok(p) => Json(p).into_response(),
        Err(e) => oops(&e, "internal v1: places failed"),
    }
}

async fn places_run(st: &AppState, user: &str) -> anyhow::Result<Vec<Place>> {
    let mut out = Vec::new();
    for p in load_places(st, user).await? {
        let proj = lean::place_projection(
            p.display_name.as_deref(),
            p.amenity_label.as_deref(),
            p.amenity_kind.as_deref(),
        )?;
        out.push(Place {
            id: p.id,
            label: proj.label,
            amenity_label: p.amenity_label,
            named: proj.named,
            category: proj.category,
            last_seen_ts: p.last_seen_ts,
        });
    }
    Ok(out)
}

/// `GET /internal/v1/place/current` → the place the owner's newest fix is in,
/// or `null`. The fix is `motion_log`'s, as `/position` reads it.
pub async fn place_now(
    State(st): State<AppState>,
    Admitted(c, _): Admitted<PlaceNowRead>,
) -> Response {
    match place_now_run(&st, &c.user).await {
        Ok(p) => Json(p).into_response(),
        Err(e) => oops(&e, "internal v1: current place failed"),
    }
}

async fn place_now_run(st: &AppState, user: &str) -> anyhow::Result<Option<CurrentPlace>> {
    let Some((_, lat, lon, _)) = newest_fix(st, user).await? else {
        return Ok(None);
    };
    let places = presence_places(st, user).await?;
    Ok(
        lean::pick_current_place(lat, lon, &places)?.map(|cp| CurrentPlace {
            id: cp.id,
            label: cp.label,
        }),
    )
}

/// `GET /internal/v1/recovery` → this morning's recovery picture.
pub async fn recovery(
    State(st): State<AppState>,
    Admitted(c, _): Admitted<RecoveryRead>,
) -> Response {
    let today = chrono::Utc::now().format("%Y-%m-%d").to_string();
    match recovery_days(&st, &c.user, &today, &today).await {
        Ok(mut days) => match days.pop() {
            Some(r) => Json(r).into_response(),
            None => oops(
                &anyhow::anyhow!("no day"),
                "internal v1: recovery answered no day",
            ),
        },
        Err(e) => oops(&e, "internal v1: recovery failed"),
    }
}

/// `GET /internal/v1/recovery/history?from=…&to=…` → one picture per day.
/// A range Lean will not answer is refused, not cut short.
pub async fn recovery_history(
    State(st): State<AppState>,
    Admitted(c, _): Admitted<RecoveryHistoryRead>,
    Query(r): Query<RecoveryRange>,
) -> Response {
    match lean::recovery_span_ok(&r.from, &r.to) {
        Ok(true) => {}
        Ok(false) => {
            return refuse(
                StatusCode::BAD_REQUEST,
                "range is backwards, malformed, or wider than 400 days",
            );
        }
        Err(e) => return oops(&e, "internal v1: judging the recovery span"),
    }
    match recovery_days(&st, &c.user, &r.from, &r.to).await {
        Ok(days) => Json(days).into_response(),
        Err(e) => oops(&e, "internal v1: recovery history failed"),
    }
}

/// Each day from `from` to `to`, judged against the 28 days behind it, so the
/// first day's baseline is as full as the last's.
async fn recovery_days(
    st: &AppState,
    user: &str,
    from: &str,
    to: &str,
) -> anyhow::Result<Vec<Recovery>> {
    let floor = lean::earliest_visible(from, 28, None)?
        .ok_or_else(|| anyhow::anyhow!("could not compute the baseline floor"))?;
    let (hrv, rhr, sleep) = load_recovery(st, user, &floor).await?;
    let stat = |s: Option<&lean::Stat>| {
        s.map(|s| Stat {
            latest: s.latest,
            mean: s.mean,
            sd: s.sd,
            n: s.n,
        })
    };
    let mut out = Vec::new();
    let mut day = from.to_string();
    loop {
        let r = lean::recovery_as_of(&day, &hrv, &rhr, &sleep)?;
        out.push(Recovery {
            as_of: r.as_of.clone(),
            sleep_hours: r.sleep_hours,
            hrv: stat(r.hrv.as_ref()),
            resting_hr: stat(r.resting_hr.as_ref()),
        });
        if day == to {
            break;
        }
        day = lean::next_day(&day)?;
    }
    Ok(out)
}
