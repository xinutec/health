//! A phone that has stopped sending its position: what ntfy is asked, over the runs of the
//! job. ntfy is a stand-in that knows one token and can be down.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, Method, StatusCode, Uri};
use backend::config::NtfyConfig;
use backend::ntfy::Ntfy;
use backend::phone_silence::tell;
use serde_json::{Value, json};
use sqlx::MySqlPool;

const TOKEN: &str = "tk_made_up";
const PAGE: &str = "https://health.example/";
/// A summer's day, 14:05 UTC: 15:05 in London.
const T: i64 = 1_782_914_700;
const MIN: i64 = 60;

#[derive(Clone, Default)]
struct StandIn {
    asked: Arc<Mutex<Vec<(String, Value)>>>,
    down: Arc<AtomicBool>,
}

impl StandIn {
    /// What it was asked since the last look.
    fn asked(&self) -> Vec<(String, Value)> {
        std::mem::take(&mut *self.asked.lock().expect("lock"))
    }
}

async fn answer(
    State(s): State<StandIn>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> StatusCode {
    let bearer = headers.get("authorization").and_then(|h| h.to_str().ok());
    if bearer != Some(&format!("Bearer {TOKEN}")) {
        return StatusCode::UNAUTHORIZED;
    }
    if s.down.load(Ordering::SeqCst) {
        return StatusCode::INTERNAL_SERVER_ERROR;
    }
    let body = if body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&body).expect("JSON")
    };
    let request = (format!("{method} {}", uri.path()), body);
    s.asked.lock().expect("lock").push(request);
    StatusCode::OK
}

/// The stand-in on a port of its own, and how to reach it.
async fn stand_in() -> (StandIn, NtfyConfig) {
    let s = StandIn::default();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("a port");
    let at = listener.local_addr().expect("its address");
    let app = axum::Router::new().fallback(answer).with_state(s.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.expect("serve") });
    let cfg = NtfyConfig {
        url: format!("http://{at}"),
        token: TOKEN.into(),
        user: "tester".into(),
    };
    (s, cfg)
}

/// The phone sends a fix, somewhere in London.
async fn fix(pool: &MySqlPool, ts: i64) {
    sqlx::query("INSERT INTO motion_log (user_id, ts, lat, lon) VALUES ('tester', ?, 51.5, -0.1)")
        .bind(ts)
        .execute(pool)
        .await
        .expect("a fix");
}

async fn clean(pool: &MySqlPool) {
    for sql in [
        "DELETE FROM motion_log WHERE user_id = 'tester'",
        "DELETE FROM sync_state WHERE user_id = 'tester'",
    ] {
        sqlx::query(sql).execute(pool).await.expect("clean");
    }
}

fn silent(clock: &str) -> (String, Value) {
    (
        "POST /".into(),
        json!({
            "topic": "health",
            "sequence_id": "phone-silence",
            "title": format!("No position since {clock}"),
            "message": "Is OwnTracks running on your phone?",
            "priority": 3,
            "click": PAGE,
        }),
    )
}

fn taken_back() -> (String, Value) {
    ("PUT /health/phone-silence/clear".into(), Value::Null)
}

/// One message for each silence, however often the job looks; gone when the phone sends
/// again.
#[tokio::test]
async fn a_silence_is_told_once_and_taken_back() {
    let (pool, _turn) = crate::database().await;
    clean(&pool).await;
    let (s, cfg) = stand_in().await;
    let http = backend::http::client().expect("client");
    let ntfy = Ntfy {
        http: &http,
        cfg: &cfg,
    };
    let look = async |now: i64| {
        tell(&pool, &ntfy, PAGE, now).await.expect("tell");
        s.asked()
    };

    assert_eq!(look(T).await, [], "no fix was ever sent");
    fix(&pool, T).await;
    assert_eq!(look(T + 119 * MIN).await, [], "one fix missed");
    assert_eq!(look(T + 134 * MIN).await, [silent("15:05")]);
    assert_eq!(look(T + 149 * MIN).await, [], "told already");

    fix(&pool, T + 180 * MIN).await;
    assert_eq!(look(T + 181 * MIN).await, [taken_back()]);
    assert_eq!(look(T + 196 * MIN).await, [], "taken back already");
    assert_eq!(look(T + 301 * MIN).await, [silent("18:05")], "silent again");
}

/// ntfy is down: the run says so, and the next one tries again.
#[tokio::test]
async fn a_message_that_could_not_go_is_tried_again() {
    let (pool, _turn) = crate::database().await;
    clean(&pool).await;
    let (s, cfg) = stand_in().await;
    let http = backend::http::client().expect("client");
    let ntfy = Ntfy {
        http: &http,
        cfg: &cfg,
    };

    fix(&pool, T).await;
    s.down.store(true, Ordering::SeqCst);
    assert!(tell(&pool, &ntfy, PAGE, T + 134 * MIN).await.is_err());
    s.down.store(false, Ordering::SeqCst);
    tell(&pool, &ntfy, PAGE, T + 149 * MIN).await.expect("tell");
    assert_eq!(s.asked(), [silent("15:05")]);

    fix(&pool, T + 150 * MIN).await;
    s.down.store(true, Ordering::SeqCst);
    assert!(tell(&pool, &ntfy, PAGE, T + 151 * MIN).await.is_err());
    s.down.store(false, Ordering::SeqCst);
    tell(&pool, &ntfy, PAGE, T + 166 * MIN).await.expect("tell");
    assert_eq!(s.asked(), [taken_back()]);
}

/// The daily question: a token ntfy does not know is found before it is needed.
#[tokio::test]
async fn ntfy_must_know_the_token() {
    let (_, mut cfg) = stand_in().await;
    let http = backend::http::client().expect("client");
    let knows = async |cfg: &NtfyConfig| Ntfy { http: &http, cfg }.check().await.is_ok();
    assert!(knows(&cfg).await);
    cfg.token = "tk_another".into();
    assert!(!knows(&cfg).await);
}
