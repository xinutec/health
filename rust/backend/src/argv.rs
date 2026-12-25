//! `backend`'s command line, declared once with clap, so `backend --help` is
//! the dispatch and cannot drift from it. In the library so the suite parses
//! the exact argv production runs (`tests/suite/usage.rs`). A parse error exits
//! 64 (`EX_USAGE`), as every subcommand always has, not clap's 2; see [`parse`].

use clap::{Args, Parser, Subcommand};

#[derive(Debug, Parser)]
#[command(
    name = "backend",
    about = "The health backend: the server, the sync and the tools"
)]
#[command(arg_required_else_help = true)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Command,
}

/// `<user> <date> [display-tz]`, shared by the one-day subcommands.
#[derive(Debug, Args)]
pub struct UserDay {
    pub user: String,
    /// YYYY-MM-DD
    pub date: String,
    /// IANA zone the day is displayed in
    pub display_tz: Option<String>,
}

#[derive(Debug, Subcommand)]
pub enum Command {
    /// read the config and prove it against the real database; read-only
    Check,
    /// the HTTP server — health-auth runs this
    Serve,
    /// the Google Health ingestion: weight, then every stream of the roster
    Sync,
    /// has each stream actually arrived? exits non-zero naming the stale ones
    Freshness,
    /// rows and date span per biometric table
    Coverage,
    /// heart rate awake and at rest, one row per day (settled 5-minute blocks)
    RestHr {
        #[arg(long)]
        json: bool,
        user: String,
        /// YYYY-MM-DD
        since: String,
        /// YYYY-MM-DD, default yesterday
        until: Option<String>,
    },
    /// resting HR / HRV / breathing rate by day, or two window means
    HrTrend {
        #[arg(long, conflicts_with = "averages")]
        json: bool,
        /// YYYY-MM-DD
        #[arg(conflicts_with = "averages")]
        since: Option<String>,
        /// two window means, split at boundary
        #[arg(long, num_args = 2, value_names = ["FROM", "BOUNDARY"])]
        averages: Option<Vec<String>>,
    },
    /// the full HRV + resting-HR history as CSV
    HrvHistory,
    /// the shape of heart_rate_zones
    ZonesCensus,
    /// every venue-prior snapshot and the current blob, as the serving path resolves them
    VenuePriorSnapshots { user: String, out_dir: String },
    /// field names and leaf types from Google Health; never values
    GoogleProbe,
    /// compare stored rows against a date
    RowsCheck {
        user: String,
        since: String,
        date: String,
    },
    /// the OwnTracks proxy's decisions, the durable copy of its log line; read-only
    OwntracksLog {
        user: String,
        #[arg(default_value_t = 200)]
        limit: i64,
    },
    /// the classification inputs for one day
    Inputs(UserDay),
    /// recompute the velocity fold
    Velocity {
        #[command(flatten)]
        day: UserDay,
        #[arg(long)]
        no_walk_match: bool,
    },
    /// the pipeline head over a fixture
    Head { fixture: String },
    /// the day fold over a fixture
    Day { fixture: String },
    /// the day fold against live data
    DayLive(UserDay),
    /// the day fold against the OSM mirror
    DayMirror {
        #[command(flatten)]
        day: UserDay,
        /// queue the lookups it misses for the drain, as a served day does (a write)
        #[arg(long)]
        queue: bool,
    },
    /// write a golden fixture for one day from the live mirror
    CaptureDay {
        user: String,
        date: String,
        out: String,
        display_tz: Option<String>,
    },
    /// re-record only a golden fixture's walkableRoads from the live mirror, in place
    RecaptureWalkable { user: String, fixture: String },
    /// answer from the live mirror only the lookups a golden fixture cannot, in place
    RecaptureAsks { user: String, fixture: String },
    /// time the HSMM decoder per frozen day, model build excluded
    DecodeBench {
        #[arg(long, default_value_t = 5)]
        runs: usize,
        days: Vec<String>,
    },
    /// the OSM mirror against a fixture
    MirrorCheck { fixture: String },
    /// the locations answer for one day
    LocationsCheck { user: String, date: String },
    /// the HSMM decode; the nightly cron
    DecodeDay {
        user: Option<String>,
        /// a day count back from today, or one YYYY-MM-DD
        #[arg(requires = "user")]
        when: Option<String>,
        #[arg(long)]
        dry_run: bool,
    },
    /// rebuild presence_log
    RefreshPresenceLog {
        #[arg(default_value_t = 30, value_parser = clap::value_parser!(i64).range(1..))]
        lookback_days: i64,
    },
    /// re-mine focus_places from PhoneTrack
    RefreshFocusPlaces {
        user: Option<String>,
        #[arg(requires = "user", value_parser = clap::value_parser!(i64).range(1..))]
        lookback_days: Option<i64>,
        #[arg(long, requires = "user")]
        dry: bool,
        /// write the mined places (id, centroid, visits, spread) as JSON
        #[arg(long, requires = "user")]
        places_out: Option<String>,
        /// write the mined priors blob, his habits included, as JSON
        #[arg(long, requires = "user")]
        priors_out: Option<String>,
        /// mine as of the end of this YYYY-MM-DD
        #[arg(long, value_parser = parse_date)]
        as_of: Option<chrono::NaiveDate>,
    },
    /// fill the rail route cache; --dry-run logs each route and writes nothing
    RefreshRailRoutes {
        #[arg(value_parser = clap::value_parser!(i64).range(1..))]
        window_days: Option<i64>,
        #[arg(long)]
        dry_run: bool,
        /// keep each route's rides and rails in this directory, for the rail
        /// corpus (real location data: never inside this repo)
        #[arg(long, requires = "dry_run")]
        dump: Option<std::path::PathBuf>,
    },
    /// queue the rail mirror's due tiles for extract-osm; fails when most are stale
    RefreshRailStops {
        #[arg(long)]
        dry_run: bool,
    },
    /// fill the phone's battery level into the fix log from PhoneTrack, for the
    /// days before the proxy recorded it; a dry run without --apply
    FillPhoneBattery {
        user: String,
        #[arg(long, default_value_t = crate::battery_forecast::HISTORY_DAYS)]
        days: i64,
        #[arg(long)]
        apply: bool,
    },
    /// queue the bus mirror's due tiles for extract-osm; fails when most are stale
    RefreshBusRoutes {
        #[arg(long)]
        dry_run: bool,
    },
    /// fetch the reverse geocodes the fold could not answer
    FetchGeocodes {
        #[arg(long)]
        dry_run: bool,
        #[arg(long, default_value_t = 200)]
        limit: i64,
    },
    /// fold several days in one process — the arena's high-water
    VelocityMany {
        user: String,
        #[arg(required = true)]
        dates: Vec<String>,
    },
    /// fill the OSM mirror where the fold found no coverage
    FetchOsm {
        #[arg(long)]
        dry_run: bool,
        #[arg(long, default_value_t = 40)]
        limit: i64,
        /// only this queue kind (`osm_railway`, …); every kind when absent
        #[arg(long)]
        kind: Option<String>,
    },
    /// queue a refresh of every box of a bucket filed under an older vocabulary
    /// (a changed road filter), behind every question a day needs
    RefreshSuperseded {
        /// the bucket (`highway`)
        #[arg(long)]
        bucket: String,
        #[arg(long)]
        dry_run: bool,
    },
    /// answer the waiting map questions and route tiles from Geofabrik extracts
    ExtractOsm {
        /// where the region files are kept (a week each)
        #[arg(long, default_value = "/data/osm")]
        dir: String,
        /// write nothing, download nothing: read the files kept, name the rest
        #[arg(long)]
        dry_run: bool,
        /// download this Geofabrik region first (an id from its index), so the
        /// old-filter refreshes in it are answered; repeatable
        #[arg(long = "fetch")]
        fetch: Vec<String>,
    },
    /// answer stored mirror boxes from an extract and compare with their rows
    ExtractCheck {
        /// the `.osm.pbf` extract
        #[arg(long)]
        pbf: String,
        /// the bucket whose boxes to answer (`highway`)
        #[arg(long)]
        bucket: String,
        /// only boxes inside `min_lat,min_lon,max_lat,max_lon` (the extract's area)
        #[arg(long)]
        within: String,
        /// only boxes fetched on or after this date (`YYYY-MM-DD`)
        #[arg(long)]
        since: String,
        /// boxes to answer, newest first
        #[arg(long, default_value_t = 10)]
        limit: i64,
    },
    /// drain the fetch queue continuously: declined asks, and the ground around new fixes
    WatchFetchQueue {
        /// seconds between looks at the queue
        #[arg(long, default_value_t = 15)]
        interval_s: u64,
        /// queue map questions and fetch geocodes, but fetch nothing from
        /// Overpass: the queue is drained elsewhere (`fetch-osm`)
        #[arg(long)]
        no_overpass: bool,
    },
    /// decode stale days continuously: what the reads queued, then the newest stale stored day
    WatchDecodeQueue {
        /// seconds to wait when nothing is stale
        #[arg(long, default_value_t = 60)]
        interval_s: u64,
    },
    /// issue a session cookie
    MintSession { user: String },
    /// revoke a session cookie
    DropSession { cookie: String },
}

fn parse_date(s: &str) -> Result<chrono::NaiveDate, String> {
    chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d").map_err(|e| format!("{s:?}: {e}"))
}

/// The process's argv parsed as `T`, or exit: 0 for `--help`, 64 for anything
/// unparseable. Examples use 2 for "no golden corpus here", so clap's 2 would
/// collide.
pub fn parse_or_exit<T: Parser>() -> T {
    T::try_parse().unwrap_or_else(|e| {
        use clap::error::ErrorKind;
        let code = match e.kind() {
            ErrorKind::DisplayHelp | ErrorKind::DisplayVersion => 0,
            _ => 64,
        };
        // `print` routes help to stdout and errors to stderr.
        let _ = e.print();
        std::process::exit(code)
    })
}

/// `backend`'s argv; see [`parse_or_exit`].
pub fn parse() -> Cli {
    parse_or_exit()
}
