//! The config layer refuses rather than defaults: a missing `DB_PASSWORD`
//! defaulted to `""` dies later at a connection, as a credential error, in a
//! CronJob nobody watches.
//!
//! One `#[test]`, in ordered sections, because `set_var` is process-global and
//! tests in one binary run in parallel; splitting would rely on
//! `--test-threads=1`. `clear_all` runs before each section.

#![expect(
    unsafe_code,
    reason = "tests of from_env set and clear the process environment, unsafe under edition 2024"
)]

use backend::config::{Config, NtfyConfig, ntfy};

/// # Safety
/// Called only from the single `#[test]` below, which nothing runs alongside.
unsafe fn set_all() {
    unsafe {
        std::env::set_var("DB_HOST", "db.example");
        std::env::set_var("DB_PORT", "3307");
        std::env::set_var("DB_USER", "syncer");
        std::env::set_var("DB_PASSWORD", "pw");
        std::env::set_var("DB_NAME", "healthdb");
    }
}

/// # Safety
/// As `set_all`.
unsafe fn clear_all() {
    unsafe {
        for k in [
            "DB_HOST",
            "DB_PORT",
            "DB_USER",
            "DB_PASSWORD",
            "DB_NAME",
            "NC_BASE_URL",
        ] {
            std::env::remove_var(k);
        }
    }
}

/// Arrange the full valid environment from scratch.
///
/// # Safety
/// As `set_all`.
unsafe fn fresh() {
    unsafe {
        clear_all();
        set_all();
    }
}

#[test]
fn the_config_layer_refuses_rather_than_defaults() {
    // ---- a complete environment parses -------------------------------------
    unsafe { fresh() };
    let c = Config::from_env().expect("a complete environment must parse");
    assert_eq!(c.db.host, "db.example");
    assert_eq!(c.db.port, 3307);
    assert_eq!(c.db.user, "syncer");
    assert_eq!(c.db.database, "healthdb");
    assert_eq!(
        c.nextcloud_base_url, None,
        "NC_BASE_URL is optional and unset here"
    );

    // ---- the optional set has defaults -------------------------------------
    unsafe { fresh() };
    unsafe {
        std::env::remove_var("DB_HOST");
        std::env::remove_var("DB_PORT");
        std::env::remove_var("DB_NAME");
    }
    let c = Config::from_env().expect("the optional set has defaults");
    assert_eq!(c.db.host, "health-db", "DB_HOST default");
    assert_eq!(c.db.port, 3306, "DB_PORT default");
    assert_eq!(c.db.database, "health", "DB_NAME default");

    // ---- the point of the file -------------------------------------------
    // Each required variable, when absent, is an error that names it. Not a
    // default, and not a generic failure an operator has to guess at.
    for key in ["DB_USER", "DB_PASSWORD"] {
        unsafe { fresh() };
        unsafe { std::env::remove_var(key) };
        match Config::from_env() {
            Ok(_) => panic!("{key} is required, but from_env succeeded without it"),
            Err(e) => {
                let msg = format!("{e:#}");
                assert!(
                    msg.contains(key),
                    "the error for a missing {key} must NAME it, so an operator reading \
                     a CronJob log knows which variable to set. Got: {msg}"
                );
            }
        }
    }

    // ---- an empty value is a mistake, not a request ------------------------
    // sqlx would accept `DB_HOST=""` and fail later with a message about the
    // network rather than about the manifest.
    unsafe { fresh() };
    unsafe {
        std::env::set_var("DB_HOST", "");
        std::env::set_var("NC_BASE_URL", "");
    }
    let c = Config::from_env().expect("empty optionals fall back to their defaults");
    assert_eq!(c.db.host, "health-db", "empty DB_HOST reads as absent");
    assert_eq!(
        c.nextcloud_base_url, None,
        "empty NC_BASE_URL reads as absent"
    );

    // ---- an unparseable port is an error, not the default ----------------
    // Unlike the optional read-only mirror: `DB_PORT=three` must not connect
    // to 3306.
    unsafe { fresh() };
    unsafe { std::env::set_var("DB_PORT", "three") };
    match Config::from_env() {
        Ok(c) => panic!(
            "a non-numeric DB_PORT must be refused, got port {}",
            c.db.port
        ),
        Err(e) => {
            let msg = format!("{e:#}");
            assert!(
                msg.contains("DB_PORT"),
                "the error must name DB_PORT: {msg}"
            );
        }
    }

    // ---- credentials cannot move the host --------------------------------
    // Generated passwords contain `@`, `/`, `?` or `#`; unencoded, `p@ss`
    // composes a URL to another host.
    unsafe { fresh() };
    unsafe {
        std::env::set_var("DB_USER", "user@name");
        std::env::set_var("DB_PASSWORD", "p@ss/w?rd#1");
    }
    let url = Config::from_env().unwrap().db.url();
    assert_eq!(
        url, "mysql://user%40name:p%40ss%2Fw%3Frd%231@db.example:3307/healthdb",
        "credentials must be percent-encoded"
    );
    assert!(
        url.ends_with("@db.example:3307/healthdb"),
        "credentials must not be able to move the host: {url}"
    );

    // ---- an explicit Nextcloud URL survives --------------------------------
    unsafe { fresh() };
    unsafe { std::env::set_var("NC_BASE_URL", "https://dash.example") };
    let c = Config::from_env().unwrap();
    assert_eq!(
        c.nextcloud_base_url.as_deref(),
        Some("https://dash.example")
    );

    // ---- a DB-only command asks for the database alone ---------------------
    // The batch CronJobs set DB_* only, so `DbConfig::from_env` must require
    // nothing else, or a job dies on a credential it never reads.
    unsafe { clear_all() };
    unsafe {
        std::env::set_var("DB_USER", "syncer");
        std::env::set_var("DB_PASSWORD", "s3cret");
    }
    let d = backend::config::DbConfig::from_env()
        .expect("a database-only command needs the database settings alone");
    assert_eq!(d.user, "syncer", "DB_USER");
    assert_eq!(d.host, "health-db", "DB_HOST defaults");
    assert_eq!(d.port, 3306, "DB_PORT defaults");
    assert_eq!(d.database, "health", "DB_NAME defaults");
    // The full config reads its database part through `DbConfig::from_env`,
    // so the same environment parses it too.
    assert!(
        Config::from_env().is_ok(),
        "the full config requires only what a DB-only command does"
    );

    // ---- the focus cron's env is DB_* + NC_*, and that must be enough ------
    // Its pod sets DB_* and NC_CLIENT_ID/NC_CLIENT_SECRET, no NC_BASE_URL (NC
    // credentials come from the database). Everything the command reads at
    // startup must resolve under exactly that.
    unsafe { clear_all() };
    unsafe {
        std::env::set_var("DB_USER", "syncer");
        std::env::set_var("DB_PASSWORD", "s3cret");
        std::env::set_var("NC_CLIENT_ID", "ncid");
        std::env::set_var("NC_CLIENT_SECRET", "ncsecret");
    }
    backend::config::DbConfig::from_env()
        .expect("the focus cron's env must satisfy the config it actually uses");
    // NC_BASE_URL is unset in production. The focus cron must still reach
    // the real Nextcloud, so it defaults rather than nullifying; a `None` here
    // would mean fetching nothing and reporting success.
    assert_eq!(
        backend::config::focus_nc_base_url(),
        backend::config::FOCUS_DEFAULT_NC_BASE_URL,
        "with NC_BASE_URL unset the focus cron must fall back to its own default"
    );
    unsafe { std::env::set_var("NC_BASE_URL", "https://nc.example") };
    assert_eq!(
        backend::config::focus_nc_base_url(),
        "https://nc.example",
        "an explicit NC_BASE_URL still wins"
    );
    // An empty value is the same silence as absent — a k8s env var set from a
    // missing secret key arrives as "".
    unsafe { std::env::set_var("NC_BASE_URL", "") };
    assert_eq!(
        backend::config::focus_nc_base_url(),
        backend::config::FOCUS_DEFAULT_NC_BASE_URL,
        "an empty NC_BASE_URL is absence, not a value"
    );

    // ---- but a DB-only command still refuses a missing password ------------
    unsafe { clear_all() };
    unsafe { std::env::set_var("DB_USER", "syncer") };
    assert!(
        backend::config::DbConfig::from_env().is_err(),
        "DB_PASSWORD is required, not defaulted to empty"
    );

    unsafe { clear_all() };
}

/// Set in part, no message would ever come, and nobody would know.
#[test]
fn ntfy_is_set_whole_or_not_at_all() {
    let set = |s: &str| Some(s.to_string());
    assert_eq!(ntfy(None, None, None).expect("unset"), None);
    assert_eq!(
        ntfy(set("http://ntfy/"), set("tk"), set("her")).expect("set"),
        Some(NtfyConfig {
            url: "http://ntfy".into(),
            token: "tk".into(),
            user: "her".into(),
        })
    );
    assert!(ntfy(set("http://ntfy"), None, set("her")).is_err());
    assert!(ntfy(None, set("tk"), None).is_err());
}
