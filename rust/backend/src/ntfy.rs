//! Messages to the owner's phone and browser through ntfy, a pod beside this app's.

use std::time::Duration;

use anyhow::{Context, Result};

use crate::config::NtfyConfig;

/// The topic this app posts to.
const TOPIC: &str = "health";
const TIMEOUT: Duration = Duration::from_secs(10);

/// One message. A later one of the same `id` replaces it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Message {
    pub id: &'static str,
    pub title: String,
    pub text: String,
    /// Shown without a sound.
    pub quiet: bool,
    /// What a tap opens.
    pub click: String,
}

pub struct Ntfy<'a> {
    pub http: &'a reqwest::Client,
    pub cfg: &'a NtfyConfig,
}

impl Ntfy<'_> {
    /// As JSON: a header carries ASCII only.
    pub async fn send(&self, m: &Message) -> Result<()> {
        self.ask(self.http.post(&self.cfg.url).json(&serde_json::json!({
            "topic": TOPIC,
            "sequence_id": m.id,
            "title": m.title,
            "message": m.text,
            // 2 makes no sound; 3 is ntfy's default.
            "priority": if m.quiet { 2 } else { 3 },
            "click": m.click,
        })))
        .await
    }

    /// Takes a message off the screen. ntfy's list keeps it, as read.
    pub async fn take_back(&self, id: &str) -> Result<()> {
        let url = format!("{}/{TOPIC}/{id}/clear", self.cfg.url);
        self.ask(self.http.put(url)).await
    }

    /// Would it take a message of ours: does it answer, and know the token?
    pub async fn check(&self) -> Result<()> {
        let url = format!("{}/v1/account", self.cfg.url);
        self.ask(self.http.get(url)).await
    }

    async fn ask(&self, request: reqwest::RequestBuilder) -> Result<()> {
        request
            .bearer_auth(&self.cfg.token)
            .timeout(TIMEOUT)
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .context("asking ntfy")?;
        Ok(())
    }
}
