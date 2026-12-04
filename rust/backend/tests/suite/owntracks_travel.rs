//! The OwnTracks proxy hands travel each newest fix, beside PhoneTrack, and
//! travel being down costs the phone nothing. No database: the proxy's own
//! writes are best-effort.

use std::sync::{Arc, Mutex};

use axum::Router;
use axum::body::Body;
use axum::extract::State;
use axum::http::{HeaderMap, Request, StatusCode};
use axum::routing::post;
use backend::config::{Config, TravelPosition};
use backend::state::AppState;
use sqlx::mysql::{MySqlConnectOptions, MySqlPoolOptions};
use tower::ServiceExt;

#[derive(Default)]
struct Seen {
    /// What travel was told, with the bearer token it came with.
    travel: Mutex<Vec<(Option<String>, serde_json::Value)>>,
}

async fn phonetrack() -> StatusCode {
    StatusCode::OK
}

async fn travel(State(s): State<Arc<Seen>>, h: HeaderMap, body: axum::Json<serde_json::Value>) {
    let auth = h
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .map(String::from);
    s.travel.lock().unwrap().push((auth, body.0));
}

async fn stand_in() -> (String, Arc<Seen>) {
    let seen = Arc::new(Seen::default());
    let app = Router::new()
        .route(
            "/apps/phonetrack/log/owntracks/{token}/{device}",
            post(phonetrack),
        )
        .route("/position", post(travel))
        .with_state(Arc::clone(&seen));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://{addr}"), seen)
}

fn app(base: &str, travel_url: String) -> Router {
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
    cfg.nextcloud_base_url = Some(base.to_string());
    cfg.owntracks_tokens = vec!["tok".into()];
    cfg.travel_position = Some(TravelPosition {
        url: travel_url,
        token: "travel-secret".into(),
    });
    backend::routes::router(AppState::new(pool, cfg, reqwest::Client::new()))
}

fn post_fixes() -> Request<Body> {
    // Two fixes in one batch, newest second; and a ping with no position.
    let body = r#"[
      {"_type":"location","lat":49.0,"lon":8.4,"tst":1900000000,"acc":12},
      {"_type":"location","lat":49.01,"lon":8.41,"tst":1900000060,"acc":8},
      {"_type":"transition","tst":1900000070}
    ]"#;
    Request::post("/owntracks/tok/phone")
        .header("authorization", "Basic dTpw")
        .header("content-type", "application/json")
        .body(Body::from(body))
        .unwrap()
}

#[tokio::test]
async fn travel_is_told_the_newest_fix_with_its_token() {
    let (base, seen) = stand_in().await;
    let res = app(&base, format!("{base}/position"))
        .oneshot(post_fixes())
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);

    // Told in the background: wait for it, boundedly.
    for _ in 0..50 {
        if !seen.travel.lock().unwrap().is_empty() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
    let told = seen.travel.lock().unwrap().clone();
    assert_eq!(told.len(), 1, "{told:?}");
    assert_eq!(told[0].0.as_deref(), Some("Bearer travel-secret"));
    assert_eq!(
        told[0].1,
        serde_json::json!({"at": 1900000060, "lat": 49.01, "lon": 8.41, "accuracy": 8.0})
    );
}

#[tokio::test]
async fn travel_down_costs_the_phone_nothing() {
    let (base, _seen) = stand_in().await;
    // Nothing listens on port 1.
    let res = app(&base, "http://127.0.0.1:1/position".into())
        .oneshot(post_fixes())
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
}
