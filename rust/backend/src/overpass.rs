//! The shape of an Overpass answer, in which the extract reader
//! ([`crate::osm_extract`]) hands over its route tiles. Nothing asks an Overpass
//! server: the public ones banned our addresses.

use anyhow::{Context, Result};

/// A body's `elements`. Missing is an empty list; malformed is an error, since a default
/// would shrink the mirror with every signal saying it worked.
pub fn elements(body: &str) -> Result<Vec<serde_json::Value>> {
    #[derive(serde::Deserialize)]
    struct Answer {
        elements: Option<Vec<serde_json::Value>>,
    }
    let a: Answer =
        serde_json::from_str(body).context("the body is not JSON with an `elements` array")?;
    Ok(a.elements.unwrap_or_default())
}
