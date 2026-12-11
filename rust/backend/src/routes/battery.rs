//! `GET /api/battery/forecast`: when the phone and the watch run out
//! (`crate::battery_forecast`). Owner only: it says where the devices are
//! now, which a share window does not cover.

use axum::Extension;
use axum::Json;
use axum::extract::State;

use crate::auth::session::UserSession;
use crate::battery_forecast;
use crate::error::{AppError, AppResult};
use crate::state::AppState;

pub async fn forecast(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
) -> AppResult<Json<battery_forecast::Both>> {
    if session.share_viewer.is_some() {
        return Err(AppError::Unauthorized);
    }
    let now = chrono::Utc::now().timestamp();
    Ok(Json(
        battery_forecast::both(&st.pool, &session.user_id, now).await?,
    ))
}
