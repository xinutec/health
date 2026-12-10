//! The one way this crate builds an HTTP client: every request has a deadline.

use std::time::Duration;

/// How long a connection may take to open.
const CONNECT: Duration = Duration::from_secs(15);
/// How long the socket may stay silent mid-request. Per read, so a long body
/// that keeps arriving is never cut off. Above Overpass's own 120 s query
/// limit, so a mirror still computing is waited for; one that has stopped
/// answering is not.
const READ: Duration = Duration::from_secs(300);

/// A client whose requests fail when the server stops answering, instead of
/// waiting for ever.
pub fn client() -> reqwest::Result<reqwest::Client> {
    reqwest::Client::builder()
        .connect_timeout(CONNECT)
        .read_timeout(READ)
        .build()
}
