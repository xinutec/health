//! Share-link management: one row per user, handing an unauthenticated
//! recipient read access to the last N days. These handlers are the only way
//! to widen or close that. The layer order they depend on is in `routes::mod`.
//!
//! `daysBack` is clamped here (400 → 365) where `?days=400` on a read is an
//! error; clients rely on both (`Verified.Share.clampShareDaysBack`,
//! `Verified.ApiWindow.validateDays`). A non-number is refused: POST then
//! defaults to 7, PATCH answers 400.
//!
//! Rotation is DELETE + INSERT in one transaction, so a leaked link dies at
//! once and no concurrent read sees the share as revoked.

use axum::extract::State;
use axum::http::StatusCode;
use axum::{Extension, Json};
use serde::Serialize;
use serde_json::Value;
use sqlx::Row;
use sqlx::mysql::MySqlRow;

use crate::auth::session::UserSession;
use crate::error::{AppError, AppResult};
use crate::state::AppState;
use crate::{lean, row_json};

/// The default window when a create request says nothing usable: a week, not
/// `SHARE_DAYS_MIN`, so a mistaken POST is not harmless.
const DEFAULT_DAYS_BACK: i64 = 7;

#[derive(serde::Deserialize)]
pub struct Body {
    #[serde(rename = "daysBack")]
    days_back: Option<Value>,
    /// Whether the link shows the day's timeline and the map.
    #[serde(rename = "shareLocation")]
    share_location: Option<bool>,
}

/// `daysBack` from a JSON body, as `clampShareDaysBack` sees it. A numeric
/// string is refused, unlike the query-parameter path, which coerces.
fn days_back_of(body: Option<&Body>) -> Option<i64> {
    let v = body?.days_back.as_ref()?;
    // `Math.floor`, so toward negative infinity — and then clamped, which is
    // why the two rounding directions cannot be told apart downstream.
    let n = v.as_f64()?;
    n.is_finite().then(|| n.floor() as i64)
}

/// `GET`/`POST`/`PATCH /share`'s answer, tagged by `active`. With no link the
/// other keys are absent, not null, so every optional skips serializing.
/// `last_accessed_at` is `Option<Option<_>>`: absent is no link, `Some(None)`
/// an unopened one, serialized as an explicit `null`.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShareStatus {
    pub active: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub days_back: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub share_location: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_accessed_at: Option<Option<String>>,
}

impl ShareStatus {
    /// "You have no share link" — an answer with a 200, not a 404.
    fn inactive() -> Self {
        Self {
            active: false,
            token: None,
            url: None,
            days_back: None,
            share_location: None,
            created_at: None,
            last_accessed_at: None,
        }
    }
}

/// One share row as the client reads it. `createdAt` uses the row renderer's
/// ISO formatter, the client's `Date` string.
fn share_json(st: &AppState, row: &MySqlRow) -> anyhow::Result<ShareStatus> {
    let token: String = row.try_get("token")?;
    let days_back: i64 = row.try_get("days_back")?;
    let share_location: bool = row.try_get("share_location")?;
    let created: chrono::NaiveDateTime = row.try_get_unchecked("created_at")?;
    let last: Option<chrono::NaiveDateTime> = row.try_get_unchecked("last_accessed_at")?;
    Ok(ShareStatus {
        active: true,
        url: Some(lean::build_share_url(&st.cfg.public_base_url, &token)?),
        token: Some(token),
        days_back: Some(days_back),
        share_location: Some(share_location),
        created_at: Some(row_json::format_date_time_iso(created)),
        last_accessed_at: Some(last.map(row_json::format_date_time_iso)),
    })
}

async fn fetch(st: &AppState, user_id: &str) -> anyhow::Result<Option<MySqlRow>> {
    Ok(sqlx::query("SELECT * FROM share_tokens WHERE user_id = ?")
        .bind(user_id)
        .fetch_optional(&st.pool)
        .await?)
}

/// `GET /share` — the current link, or `{active: false}`.
pub async fn get(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
) -> AppResult<Json<ShareStatus>> {
    Ok(Json(match fetch(&st, &session.user_id).await? {
        // `{active: false}` and a 200, not a 404. "You have no share link" is
        // an answer, and the settings page renders it as the create button.
        None => ShareStatus::inactive(),
        Some(row) => share_json(&st, &row)?,
    }))
}

/// `POST /share` — create or rotate. The previous token stops working.
pub async fn post(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
    body: Option<Json<Body>>,
) -> AppResult<Json<ShareStatus>> {
    let requested = days_back_of(body.as_ref().map(|Json(b)| b));
    let days_back = lean::clamp_share_days_back(requested)?.unwrap_or(DEFAULT_DAYS_BACK);

    // A rotation keeps the link's location setting unless the request says.
    let requested_location = body.as_ref().and_then(|Json(b)| b.share_location);
    let share_location = match requested_location {
        Some(v) => v,
        None => match fetch(&st, &session.user_id).await? {
            Some(row) => row.try_get("share_location")?,
            None => true,
        },
    };

    let row = rotate(&st, &session.user_id, days_back, share_location).await?;
    Ok(Json(share_json(&st, &row)?))
}

/// DELETE + INSERT in one transaction, or a concurrent read between them would
/// report the share revoked.
async fn rotate(
    st: &AppState,
    user_id: &str,
    days_back: i64,
    share_location: bool,
) -> anyhow::Result<MySqlRow> {
    let token = crate::auth::session::mint_share_token()?;
    let mut tx = st.pool.begin().await?;
    sqlx::query("DELETE FROM share_tokens WHERE user_id = ?")
        .bind(user_id)
        .execute(&mut *tx)
        .await?;
    sqlx::query(
        "INSERT INTO share_tokens (user_id, token, days_back, share_location) VALUES (?, ?, ?, ?)",
    )
    .bind(user_id)
    .bind(&token)
    .bind(days_back)
    .bind(share_location)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    fetch(st, user_id)
        .await?
        .ok_or_else(|| anyhow::anyhow!("share row vanished immediately after insert"))
}

/// `PATCH /share` — retune the window without rotating, so the link keeps
/// working.
pub async fn patch(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
    body: Option<Json<Body>>,
) -> AppResult<Json<ShareStatus>> {
    let body = body.map(|Json(b)| b);
    let share_location = body.as_ref().and_then(|b| b.share_location);
    let asks_days = body.as_ref().is_some_and(|b| b.days_back.is_some());
    let requested = days_back_of(body.as_ref());
    // Rejects where POST defaults: a malformed patch must not retune a live
    // link. A body setting only `shareLocation` keeps the window.
    let days_back = lean::clamp_share_days_back(requested)?;
    if days_back.is_none() && (asks_days || share_location.is_none()) {
        let why = "daysBack must be a number in [1, 365]";
        return Err(AppError::BadRequest(why.to_string()));
    }

    sqlx::query(
        "UPDATE share_tokens SET days_back = COALESCE(?, days_back), \
         share_location = COALESCE(?, share_location) WHERE user_id = ?",
    )
    .bind(days_back)
    .bind(share_location)
    .bind(&session.user_id)
    .execute(&st.pool)
    .await?;
    // 404 rather than creating one. An update to a share that does not
    // exist is a mistake worth reporting, not an invitation to open access.
    let row = fetch(&st, &session.user_id).await?;
    Ok(Json(share_json(&st, &row.ok_or(AppError::NotFound)?)?))
}

/// `DELETE /share` — revoke. 204, and idempotent: revoking a share that is
/// already gone is a success, because the caller's intent is satisfied.
pub async fn delete(
    State(st): State<AppState>,
    Extension(session): Extension<UserSession>,
) -> AppResult<StatusCode> {
    sqlx::query("DELETE FROM share_tokens WHERE user_id = ?")
        .bind(&session.user_id)
        .execute(&st.pool)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}
