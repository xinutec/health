//! A phone that has stopped sending its position: what ntfy is asked, over the runs of the
//! job.

use std::sync::atomic::Ordering;

use backend::config::NtfyConfig;
use backend::ntfy::Ntfy;
use backend::phone_trouble::tell;
use sqlx::MySqlPool;

use crate::stand_in::{Asked, PAGE, clean, posted, stand_in, taken_back};

/// A summer's day, 14:05 UTC: 15:05 in London.
const T: i64 = 1_782_914_700;
const MIN: i64 = 60;

/// The phone sends a fix, somewhere in London.
async fn fix(pool: &MySqlPool, ts: i64) {
    sqlx::query("INSERT INTO motion_log (user_id, ts, lat, lon) VALUES ('tester', ?, 51.5, -0.1)")
        .bind(ts)
        .execute(pool)
        .await
        .expect("a fix");
}

fn silent(clock: &str) -> Asked {
    posted(
        "phone-silence",
        &format!("No position since {clock}"),
        "Is OwnTracks running on your phone?",
    )
}

fn sends_again() -> Asked {
    taken_back("phone-silence")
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
    assert_eq!(look(T + 181 * MIN).await, [sends_again()]);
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
    assert_eq!(s.asked(), [sends_again()]);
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
