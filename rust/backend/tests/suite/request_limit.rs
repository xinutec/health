//! No request outlives the limit, and one that would is dropped with what it
//! holds: requests suspended for good once held every pool connection, and the
//! phone's location posts waited behind them until they failed.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use axum::Router;
use axum::body::Body;
use axum::http::{Request, StatusCode};
use axum::routing::get;
use backend::routes::bounded;
use tower::ServiceExt;

/// Sets its flag when dropped: stands for a pool connection a handler holds.
struct Held(Arc<AtomicBool>);

impl Drop for Held {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

fn app(released: Arc<AtomicBool>) -> Router {
    Router::new()
        .route(
            "/stuck",
            get(move || {
                let held = Held(Arc::clone(&released));
                async move {
                    let _held = held;
                    std::future::pending::<()>().await;
                    "never"
                }
            }),
        )
        .route("/quick", get(|| async { "ok" }))
        .layer(axum::middleware::from_fn(|req, next| {
            bounded(Duration::from_millis(100), req, next)
        }))
}

#[tokio::test]
async fn a_request_past_the_limit_is_dropped_with_what_it_held() {
    let released = Arc::new(AtomicBool::new(false));
    let res = tokio::time::timeout(
        Duration::from_secs(10),
        app(Arc::clone(&released)).oneshot(Request::get("/stuck").body(Body::empty()).unwrap()),
    )
    .await
    .expect("the limit answers, not the test's timeout")
    .unwrap();
    assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert!(
        released.load(Ordering::SeqCst),
        "what the request held is let go"
    );
}

#[tokio::test]
async fn a_request_inside_the_limit_is_untouched() {
    let res = app(Arc::new(AtomicBool::new(false)))
        .oneshot(Request::get("/quick").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
}

/// The limit stays above a Lean call's own, so a request waiting on one sees
/// that call's answer or error, not the limit.
#[test]
fn the_limit_is_above_a_lean_calls() {
    assert!(backend::routes::REQUEST_LIMIT > Duration::from_secs(600));
}
