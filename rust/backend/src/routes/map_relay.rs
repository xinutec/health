//! `/api/map-relay`: the owner's open app asks Overpass for one queued map
//! question and hands the answer back (`crate::osm_relay`).
//!
//! `GET progress` says how much of the map queue is left. Three POSTs: `lease`
//! hands out a question (204 when none is due);
//! `{id}/answer` takes the gzipped answer and `{id}/failed` a `{"why": …}`, each
//! refused with 410 once the lease is gone, answered or expired. An answer that
//! is Overpass refusing the device is 422, so the device backs off.
//!
//! Owner only: a share recipient fetches nothing into the owner's mirror.

use axum::Extension;
use axum::Json;
use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use serde::Deserialize;

use crate::auth::session::UserSession;
use crate::error::{AppError, AppResult};
use crate::state::AppState;
use crate::{lean, osm_relay};

/// A share recipient's session may not relay.
fn owner_only(session: &UserSession) -> AppResult<()> {
    if session.share_viewer.is_some() {
        return Err(AppError::Unauthorized);
    }
    Ok(())
}

fn taken(t: osm_relay::Taken) -> Response {
    match t {
        osm_relay::Taken::Stored => StatusCode::NO_CONTENT.into_response(),
        osm_relay::Taken::NoLease => StatusCode::GONE.into_response(),
        // The device's next look waits, as after any refused request.
        osm_relay::Taken::Refused(why) => (
            StatusCode::UNPROCESSABLE_ENTITY,
            format!("Overpass refused: {why}"),
        )
            .into_response(),
    }
}

pub async fn progress(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
) -> AppResult<Json<osm_relay::Progress>> {
    owner_only(&session)?;
    Ok(Json(osm_relay::progress(&st.pool).await?))
}

/// Nothing is handed out: overpass-api.de has banned the owner's addresses as
/// well as the server's, and its policy is past our volume, so no device asks
/// it any more. A device that asks is told nothing is due.
pub async fn lease(Extension(session): Extension<UserSession>) -> AppResult<Response> {
    owner_only(&session)?;
    Ok(StatusCode::NO_CONTENT.into_response())
}

pub async fn answer(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
    Path(id): Path<osm_relay::LeaseId>,
    body: Bytes,
) -> AppResult<Response> {
    owner_only(&session)?;
    if body.is_empty() {
        return Err(AppError::BadRequest("an empty answer".into()));
    }
    Ok(taken(osm_relay::answer(&st.pool, id, &body).await?))
}

#[derive(Deserialize)]
pub struct Failure {
    why: String,
}

pub async fn failed(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
    Path(id): Path<osm_relay::LeaseId>,
    Json(f): Json<Failure>,
) -> AppResult<Response> {
    owner_only(&session)?;
    let why: String = lean::one_line(&f.why, 200)?;
    Ok(taken(osm_relay::failed(&st.pool, id, &why).await?))
}
