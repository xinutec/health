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

    /// `GET`: the owner's places, for a picker: [`Place`]s.
    pub const PLACES: &str = "/internal/v1/places";

    /// `GET`: the place the owner's newest fix is in, or `null`:
    /// [`CurrentPlace`].
    pub const PLACE_NOW: &str = "/internal/v1/place/current";

    /// `GET`: the recovery picture this morning: [`Recovery`].
    pub const RECOVERY: &str = "/internal/v1/recovery";

    /// `GET` with [`RecoveryRange`]: one [`Recovery`] per day.
    pub const RECOVERY_HISTORY: &str = "/internal/v1/recovery/history";

    /// A mined place's id: its own type, so it cannot be passed where another
    /// number is meant. A plain number on the wire.
    #[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
    #[cfg_attr(feature = "sqlx", derive(sqlx::Type), sqlx(transparent))]
    pub struct PlaceId(pub i64);

    impl std::fmt::Display for PlaceId {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            self.0.fmt(f)
        }
    }

    /// A place health has mined from the owner's days.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Place {
        pub id: PlaceId,
        /// What to call it: "Home", a venue's name, or "Stay".
        pub label: String,
        pub amenity_label: Option<String>,
        /// Recognisable in a picker: a bare "Stay" has a label but is not
        /// named, as several are indistinguishable.
        pub named: bool,
        /// Health's coarse venue class ("food", "leisure", …), when mined.
        pub category: Option<String>,
        /// Unix seconds.
        pub last_seen_ts: Option<i64>,
    }

    /// The place the owner is in: nearest within its radius.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct CurrentPlace {
        pub id: PlaceId,
        pub label: String,
    }

    /// A metric's latest reading and the baseline behind it. With one reading
    /// `n` is 0 and the mean is that reading.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Stat {
        pub latest: f64,
        /// The day that reading is of, `YYYY-MM-DD`: before the morning's sync, or after a
        /// night without the watch, an earlier one than asked for.
        pub latest_on: Option<String>,
        pub mean: f64,
        pub sd: f64,
        pub n: i64,
    }

    /// The raw recovery picture as of one morning: numbers, never a score.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Recovery {
        /// `YYYY-MM-DD`.
        pub as_of: String,
        pub sleep_hours: Option<f64>,
        /// The day that sleep is of, as [`Stat::latest_on`].
        pub sleep_on: Option<String>,
        pub hrv: Option<Stat>,
        pub resting_hr: Option<Stat>,
    }

    /// Days, `YYYY-MM-DD`, both ends included; health refuses a range wider
    /// than it answers rather than cutting it short.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    pub struct RecoveryRange {
        pub from: String,
        pub to: String,
    }

    /// `GET`: what the owner is doing now, as health's decoded day says it,
    /// or `null`: [`Now`].
    pub const NOW: &str = "/internal/v1/now";

    /// How the owner is moving, as health's decoder names it.
    #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
    #[serde(rename_all = "lowercase")]
    pub enum Doing {
        /// Staying, at a place or not.
        Stationary,
        Walking,
        Train,
        Driving,
        /// A mode this version does not name.
        #[serde(other)]
        Other,
    }

    /// What the owner is doing, observed: health says nothing past `until`,
    /// the newest fix its decode saw.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub struct Now {
        pub doing: Doing,
        /// "Metropolitan Line", on a train whose line is known.
        pub line: Option<String>,
        /// The place, when staying at one health has mined.
        pub place: Option<CurrentPlace>,
        /// Unix seconds: since when.
        pub since: i64,
        /// Unix seconds: observed up to.
        pub until: i64,
    }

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
