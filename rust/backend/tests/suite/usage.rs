//! `backend`'s command line (`backend::argv`), rendered by clap from the enum
//! the dispatch matches on. Pinned: every subcommand says what it does, and the
//! argv production runs parses to what it means.

use backend::argv::{Cli, Command};
use clap::{CommandFactory, Parser};

fn parse(argv: &[&str]) -> Result<Command, clap::Error> {
    Cli::try_parse_from(std::iter::once("backend").chain(argv.iter().copied())).map(|c| c.command)
}

#[test]
fn the_definition_is_well_formed() {
    Cli::command().debug_assert();
}

/// A subcommand with no line in `--help` is undocumented, not just thin.
#[test]
fn every_subcommand_says_what_it_does() {
    for sub in Cli::command().get_subcommands() {
        let about = sub.get_about().map(|a| a.to_string()).unwrap_or_default();
        assert!(
            !about.trim().is_empty(),
            "{} has no description",
            sub.get_name()
        );
    }
}

/// Every argv the cluster runs (the CronJobs and `health-auth`, read from the
/// live namespace), parsed to what it meant before clap.
#[test]
fn every_production_argv_parses_as_it_did() {
    assert!(matches!(parse(&["serve"]), Ok(Command::Serve)));
    assert!(matches!(parse(&["sync"]), Ok(Command::Sync)));
    assert!(matches!(parse(&["freshness"]), Ok(Command::Freshness)));
    assert!(matches!(
        parse(&["refresh-bus-routes"]),
        Ok(Command::RefreshBusRoutes { dry_run: false })
    ));
    assert!(matches!(
        parse(&["refresh-rail-stops"]),
        Ok(Command::RefreshRailStops { dry_run: false })
    ));
    assert!(matches!(
        parse(&["refresh-rail-routes"]),
        Ok(Command::RefreshRailRoutes {
            window_days: None,
            dry_run: false,
            dump: None
        })
    ));
    assert!(matches!(
        parse(&["refresh-rail-routes", "21", "--dry-run"]),
        Ok(Command::RefreshRailRoutes {
            window_days: Some(21),
            dry_run: true,
            dump: None
        })
    ));
    // A dump holds real rides, so it never comes with a write.
    assert!(parse(&["refresh-rail-routes", "--dump", "x"]).is_err());
    assert!(matches!(
        parse(&["refresh-presence-log", "90"]),
        Ok(Command::RefreshPresenceLog { lookback_days: 90 })
    ));
    assert!(matches!(
        parse(&["fetch-geocodes", "--limit", "200"]),
        Ok(Command::FetchGeocodes {
            dry_run: false,
            limit: 200
        })
    ));
    assert!(matches!(
        parse(&["watch-fetch-queue"]),
        Ok(Command::WatchFetchQueue {
            interval_s: 15,
            no_overpass: false
        })
    ));
    assert!(matches!(
        parse(&["refresh-superseded", "--bucket", "highway", "--dry-run"]),
        Ok(Command::RefreshSuperseded { dry_run: true, .. })
    ));
    assert!(matches!(
        parse(&["fill-phone-battery", "someone"]),
        Ok(Command::FillPhoneBattery {
            days: 28,
            apply: false,
            ..
        })
    ));
    assert!(matches!(
        parse(&["watch-fetch-queue", "--no-overpass"]),
        Ok(Command::WatchFetchQueue {
            interval_s: 15,
            no_overpass: true
        })
    ));
    match parse(&["refresh-focus-places"]) {
        Ok(Command::RefreshFocusPlaces {
            user: None,
            lookback_days: None,
            dry: false,
            ..
        }) => {}
        other => panic!("refresh-focus-places: {other:?}"),
    }
    match parse(&["decode-day", "someone", "7"]) {
        Ok(Command::DecodeDay {
            user: Some(u),
            when: Some(w),
            dry_run: false,
        }) => {
            assert_eq!((u.as_str(), w.as_str()), ("someone", "7"));
        }
        other => panic!("decode-day: {other:?}"),
    }
    match parse(&["velocity-many", "someone", "2026-09-21", "2026-09-12"]) {
        Ok(Command::VelocityMany { user, dates }) => {
            assert_eq!(user, "someone");
            assert_eq!(dates, ["2026-09-21", "2026-09-12"]);
        }
        other => panic!("velocity-many: {other:?}"),
    }
}

/// The by-hand forms whose shape was irregular before clap.
#[test]
fn the_irregular_forms_keep_their_meaning() {
    match parse(&["hr-trend", "--averages", "2026-06-01", "2026-07-01"]) {
        Ok(Command::HrTrend {
            json: false,
            since: None,
            averages: Some(a),
        }) => {
            assert_eq!(a, ["2026-06-01", "2026-07-01"]);
        }
        other => panic!("hr-trend --averages: {other:?}"),
    }
    assert!(matches!(
        parse(&["hr-trend", "2026-06-10", "--json"]),
        Ok(Command::HrTrend {
            json: true,
            since: Some(_),
            averages: None
        })
    ));
    assert!(matches!(
        parse(&["velocity", "u", "2026-09-30", "--no-walk-match"]),
        Ok(Command::Velocity {
            no_walk_match: true,
            ..
        })
    ));
    assert!(matches!(
        parse(&["day-mirror", "u", "2026-09-30"]),
        Ok(Command::DayMirror { queue: false, .. })
    ));
    assert!(matches!(
        parse(&["decode-bench", "--runs", "3", "2026-05-12"]),
        Ok(Command::DecodeBench { runs: 3, .. })
    ));
}

/// A typo is refused, never ignored: `sync`'s one flag decides whether durable
/// backfill state is written, so a misspelling must not run the full sync.
#[test]
fn what_it_cannot_parse_it_refuses() {
    assert!(parse(&["sync", "--forwrd-only"]).is_err());
    assert!(parse(&["refresh-presence-log", "0"]).is_err());
    assert!(
        parse(&["refresh-focus-places", "--dry"]).is_err(),
        "sinks need a user"
    );
    assert!(parse(&["google-backfill-sleep", "7", "--allow-shrink"]).is_err());
    assert!(parse(&["hr-trend", "--json", "--averages", "a", "b"]).is_err());
    assert!(
        parse(&["velocity-many", "someone"]).is_err(),
        "at least one date"
    );
    assert!(parse(&["no-such-command"]).is_err());
}
