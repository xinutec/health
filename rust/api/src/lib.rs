//! The types health's internal API speaks, shared with the services that
//! call it (travel, coach). A caller pins this crate by commit, so a renamed
//! field fails its build instead of its requests.
//!
//! Every path is versioned. A breaking change is a new module served beside
//! the old one until each caller has moved; within a version, fields are only
//! ever added, as `Option`s.

/// The first version.
pub mod v1 {
    use serde::{Deserialize, Serialize};

    /// The header a caller's token goes in. The token names the caller, and
    /// health decides whose data and which endpoints it may read.
    pub const TOKEN_HEADER: &str = "x-service-token";

    /// `GET`: the owner's newest position, or `null`.
    pub const POSITION: &str = "/internal/v1/position";

    /// `GET` with [`JourneysQuery`]: [`Journeys`].
    pub const JOURNEYS: &str = "/internal/v1/journeys";

    /// The newest fix the owner's phone reported.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Position {
        pub lat: f64,
        pub lon: f64,
        /// Metres, as the phone estimated it.
        pub accuracy_m: Option<f64>,
        /// Unix seconds.
        pub taken_at: i64,
    }

    /// From one point to another. Health matches each to a place it knows
    /// within that place's radius; the caller keeps its own places.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct JourneysQuery {
        pub from_lat: f64,
        pub from_lon: f64,
        pub to_lat: f64,
        pub to_lon: f64,
        /// How many days back to look; health caps it.
        pub days: Option<u32>,
    }

    /// How spread a set of durations is, in minutes.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Spread {
        pub n: u32,
        pub median_min: f64,
        pub p80_min: f64,
        pub p90_min: f64,
    }

    /// Door to door for the journeys that began on one line.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct ByLine {
        /// As health names it: "Metropolitan Line".
        pub line: String,
        pub door_to_door: Spread,
    }

    /// What health's days say about going from one place to the other by
    /// train. Detours do not count.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Journeys {
        /// Whether each point matched a place health knows; without both,
        /// `n` is 0.
        pub from_known: bool,
        pub to_known: bool,
        /// The days looked at.
        pub days: u32,
        pub n: u32,
        /// Leaving until the first train moves: the walk and the platform.
        pub access: Option<Spread>,
        /// The walking within `access` alone.
        pub walking: Option<Spread>,
        /// Most journeys first.
        pub by_first_line: Vec<ByLine>,
    }
}
