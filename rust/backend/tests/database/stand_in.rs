//! ntfy as the tests have it: it knows one token, can be down, and keeps what it was asked.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, Method, StatusCode, Uri};
use backend::config::NtfyConfig;
use serde_json::{Value, json};
use sqlx::MySqlPool;

const TOKEN: &str = "tk_made_up";
/// What a tap on a message opens.
pub const PAGE: &str = "https://health.example/";

/// A request: what was asked, and its body.
pub type Asked = (String, Value);

#[derive(Clone, Default)]
pub struct StandIn {
    asked: Arc<Mutex<Vec<Asked>>>,
    pub down: Arc<AtomicBool>,
}

impl StandIn {
    /// What it was asked since the last look.
    pub fn asked(&self) -> Vec<Asked> {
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
pub async fn stand_in() -> (StandIn, NtfyConfig) {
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

/// A message posted by day.
pub fn posted(id: &str, title: &str, text: &str) -> Asked {
    (
        "POST /".into(),
        json!({
            "topic": "health",
            "sequence_id": id,
            "title": title,
            "message": text,
            "priority": 3,
            "click": PAGE,
        }),
    )
}

pub fn taken_back(id: &str) -> Asked {
    (format!("PUT /health/{id}/clear"), Value::Null)
}

/// Nothing is known of the stand-in's user, nor was anything told.
pub async fn clean(pool: &MySqlPool) {
    for sql in [
        "DELETE FROM motion_log WHERE user_id = 'tester'",
        "DELETE FROM decoded_days WHERE user_id = 'tester'",
        "DELETE FROM sync_state WHERE user_id = 'tester'",
    ] {
        sqlx::query(sql).execute(pool).await.expect("clean");
    }
}
