//! `/internal/v1/*`: a token names its caller, and the caller reads only what
//! `Verified.InternalAccess` gives it. No database: every refusal comes before
//! one, and an admitted call fails at the unreachable pool, which is how it
//! shows it was admitted.

use axum::body::Body;
use axum::http::{Request, StatusCode};
use backend::config::{Config, Service, callers};
use backend::state::AppState;
use sqlx::mysql::{MySqlConnectOptions, MySqlPoolOptions};
use tower::ServiceExt;

fn app() -> axum::Router {
    let pool = MySqlPoolOptions::new()
        .max_connections(1)
        .acquire_timeout(std::time::Duration::from_millis(200))
        .connect_lazy_with(
            MySqlConnectOptions::new()
                .host("127.0.0.1")
                .port(1)
                .database("nowhere"),
        );
    let mut cfg = Config::for_test();
    cfg.callers = callers(
        Some("owner".into()),
        &[
            (Service::Travel, Some("travel-token".into())),
            (Service::Coach, Some("coach-token".into())),
        ],
    )
    .unwrap();
    backend::routes::router(AppState::new(pool, cfg, reqwest::Client::new()))
}

async fn get(path: &str, token: Option<&str>) -> StatusCode {
    let mut req = Request::get(path);
    if let Some(t) = token {
        req = req.header(health_api::v1::TOKEN_HEADER, t);
    }
    app()
        .oneshot(req.body(Body::empty()).unwrap())
        .await
        .unwrap()
        .status()
}

const JOURNEYS: &str = "/internal/v1/journeys?fromLat=51.5&fromLon=-0.3&toLat=51.53&toLon=-0.12";

#[tokio::test]
async fn no_token_or_an_unknown_one_is_unauthorized() {
    assert_eq!(
        get(health_api::v1::POSITION, None).await,
        StatusCode::UNAUTHORIZED
    );
    assert_eq!(
        get(health_api::v1::POSITION, Some("guess")).await,
        StatusCode::UNAUTHORIZED
    );
}

#[tokio::test]
async fn a_caller_reads_only_what_it_is_given() {
    // coach has a token, but not this endpoint.
    assert_eq!(
        get(health_api::v1::POSITION, Some("coach-token")).await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        get(JOURNEYS, Some("coach-token")).await,
        StatusCode::FORBIDDEN
    );
    // travel has neither of coach's.
    for coach_only in [
        health_api::v1::PLACES,
        health_api::v1::PLACE_NOW,
        health_api::v1::RECOVERY,
    ] {
        assert_eq!(
            get(coach_only, Some("travel-token")).await,
            StatusCode::FORBIDDEN
        );
        // coach gets as far as the database.
        assert_eq!(
            get(coach_only, Some("coach-token")).await,
            StatusCode::INTERNAL_SERVER_ERROR
        );
    }
    // "now" is travel's, not coach's.
    assert_eq!(
        get(health_api::v1::NOW, Some("coach-token")).await,
        StatusCode::FORBIDDEN
    );
    assert_eq!(
        get(health_api::v1::NOW, Some("travel-token")).await,
        StatusCode::INTERNAL_SERVER_ERROR
    );
    // travel is admitted to both of its own: it gets as far as the database.
    assert_eq!(
        get(health_api::v1::POSITION, Some("travel-token")).await,
        StatusCode::INTERNAL_SERVER_ERROR
    );
    assert_eq!(
        get(JOURNEYS, Some("travel-token")).await,
        StatusCode::INTERNAL_SERVER_ERROR
    );
}

#[test]
fn a_token_without_a_user_is_refused_and_none_admits_nobody() {
    assert!(callers(None, &[(Service::Travel, Some("t".into()))]).is_err());
    assert!(
        callers(None, &[(Service::Travel, None)])
            .unwrap()
            .is_empty()
    );
    let set = callers(
        Some("owner".into()),
        &[(Service::Travel, Some("t".into())), (Service::Coach, None)],
    )
    .unwrap();
    assert_eq!(set.len(), 1);
    assert_eq!(set[0].service, Service::Travel);
    assert_eq!(set[0].user, "owner");
}

#[tokio::test]
async fn a_recovery_range_lean_will_not_answer_is_refused() {
    let backwards = "/internal/v1/recovery/history?from=2026-12-07&to=2026-12-01";
    assert_eq!(
        get(backwards, Some("coach-token")).await,
        StatusCode::BAD_REQUEST
    );
}
