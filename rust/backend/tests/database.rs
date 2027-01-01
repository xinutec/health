//! What the route mirror keeps of the bus routes the map has changed, against a real MariaDB:
//! the SQL is the rule here, and nothing else checks it.
//!
//! ⚠ Without a database these FAIL rather than skip: a skip would leave the SQL unchecked
//! and look green. The gate's row supplies a throwaway one (`HEALTH_TEST_DATABASE_URL`).

use std::collections::BTreeSet;

use backend::classification_inputs::bus_route_cache;
use backend::lean::{ExtractedRoute, MirrorTile, RouteStop, tile_key};
use backend::osm_mirror::OsmId;
use backend::route_mirror::{merge_tile, retire_unplannable};
use sqlx::pool::PoolConnection;
use sqlx::{MySql, MySqlPool};

/// A migrated database with the routes' tables empty. One test at a time, since they share
/// them, and each runs in a process of its own: the database holds the lock, as long as the
/// connection that took it.
async fn setup() -> (MySqlPool, PoolConnection<MySql>) {
    let url = std::env::var("HEALTH_TEST_DATABASE_URL")
        .expect("HEALTH_TEST_DATABASE_URL names a throwaway MariaDB; the gate supplies one");
    let pool = backend::db::connect(&url).await.expect("connect");
    let mut turn = pool.acquire().await.expect("a connection");
    let mine: Option<i64> = sqlx::query_scalar("SELECT GET_LOCK('routes', 300)")
        .fetch_one(&mut *turn)
        .await
        .expect("lock");
    assert_eq!(mine, Some(1), "the other tests still hold the tables");
    backend::schema::migrate(&pool).await.expect("migrate");
    for sql in ["DELETE FROM bus_route_cache", "DELETE FROM bus_route_past"] {
        sqlx::query(sql).execute(&pool).await.expect("clean");
    }
    (pool, turn)
}

const TILE: MirrorTile = MirrorTile {
    min_lat: 51.5,
    max_lat: 51.6,
    min_lon: -0.2,
    max_lon: -0.1,
};

/// A made-up route by its stops' names.
fn route(id: i64, line: &str, stops: &[&str]) -> ExtractedRoute {
    ExtractedRoute {
        osm_relation_id: OsmId(id),
        route_type: None,
        route_ref: Some(line.into()),
        route_name: None,
        stops: stops
            .iter()
            .zip(0_i32..)
            .map(|(name, seq)| RouteStop {
                name: Some((*name).into()),
                lat: 51.5 + f64::from(seq) * 0.01,
                lon: -0.15,
                seq: i64::from(seq),
            })
            .collect(),
    }
}

/// The day `days` before the database's today.
async fn ago(pool: &MySqlPool, days: i64) -> String {
    sqlx::query_scalar("SELECT CAST(DATE_SUB(CURDATE(), INTERVAL ? DAY) AS CHAR)")
        .bind(days)
        .fetch_one(pool)
        .await
        .expect("a date")
}

/// Each route as `line: first stop … last stop`.
fn said(routes: &serde_json::Value) -> Vec<String> {
    let text = |v: &serde_json::Value| v.as_str().unwrap_or("-").to_string();
    routes
        .as_array()
        .expect("a list")
        .iter()
        .map(|r| {
            let stops = r["stops"].as_array().expect("stops");
            format!(
                "{}: {} … {}",
                text(&r["routeRef"]),
                text(&stops[0]["name"]),
                text(&stops[stops.len() - 1]["name"])
            )
        })
        .collect()
}

async fn buses(pool: &MySqlPool, days_ago: i64) -> Vec<String> {
    let day = ago(pool, days_ago).await;
    said(&bus_route_cache(pool, &day).await.expect("bus routes"))
}

async fn kept(pool: &MySqlPool) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM bus_route_past")
        .fetch_one(pool)
        .await
        .expect("count")
}

/// What was kept today, as if it had been kept `days` ago.
async fn age(pool: &MySqlPool, days: i64) {
    sqlx::query("UPDATE bus_route_past SET until_day = DATE_SUB(CURDATE(), INTERVAL ? DAY) WHERE until_day = CURDATE()")
        .bind(days)
        .execute(pool)
        .await
        .expect("age");
}

/// A bus is cut short and another takes over its end: a ride of before then was still with
/// the first.
#[tokio::test]
async fn a_past_day_is_read_with_the_routes_of_its_time() {
    let (pool, _turn) = setup().await;
    let before = [
        route(1, "38", &["Alpha", "Beta", "Gamma"]),
        route(2, "19", &["Alpha", "Delta"]),
    ];
    let after = [
        route(1, "38", &["Alpha", "Beta"]),
        route(2, "19", &["Alpha", "Gamma"]),
    ];
    merge_tile(&pool, "bus", &TILE, &before)
        .await
        .expect("merge");
    assert_eq!(kept(&pool).await, 0, "the first answer replaces nothing");
    merge_tile(&pool, "bus", &TILE, &before)
        .await
        .expect("merge");
    assert_eq!(
        kept(&pool).await,
        0,
        "the same answer again changes nothing"
    );

    merge_tile(&pool, "bus", &TILE, &after)
        .await
        .expect("merge");
    assert_eq!(
        buses(&pool, 0).await,
        ["38: Alpha … Beta", "19: Alpha … Gamma"]
    );
    for days in [1, 200] {
        assert_eq!(
            buses(&pool, days).await,
            ["38: Alpha … Gamma", "19: Alpha … Delta"]
        );
    }
}

/// Each day finds the version that stood then, however often a route has changed; and of two
/// changes on one day, what was read until that day.
#[tokio::test]
async fn a_day_between_two_changes_finds_the_one_between() {
    let (pool, _turn) = setup().await;
    let read = |end: &str| route(1, "38", &["A", end]);
    merge_tile(&pool, "bus", &TILE, &[read("B")])
        .await
        .expect("merge");
    for (end, days) in [("C", 10), ("D", 5)] {
        merge_tile(&pool, "bus", &TILE, &[read(end)])
            .await
            .expect("merge");
        age(&pool, days).await;
    }
    for end in ["E", "F"] {
        merge_tile(&pool, "bus", &TILE, &[read(end)])
            .await
            .expect("merge");
    }
    assert_eq!(buses(&pool, 20).await, ["38: A … B"]);
    assert_eq!(buses(&pool, 7).await, ["38: A … C"]);
    assert_eq!(
        buses(&pool, 1).await,
        ["38: A … D"],
        "not E, which stood for no whole day"
    );
    assert_eq!(buses(&pool, 0).await, ["38: A … F"]);
}

/// A route the map drops, and one whose tile the plan no longer names, stay for the days
/// they ran.
#[tokio::test]
async fn a_route_that_is_gone_stays_for_its_days() {
    let (pool, _turn) = setup().await;
    let (one, two) = (route(1, "38", &["A", "B"]), route(2, "19", &["C", "D"]));
    merge_tile(&pool, "bus", &TILE, &[one.clone(), two.clone()])
        .await
        .expect("merge");
    merge_tile(&pool, "bus", &TILE, std::slice::from_ref(&one))
        .await
        .expect("merge");
    assert_eq!(buses(&pool, 0).await, ["38: A … B"]);
    assert_eq!(buses(&pool, 1).await, ["38: A … B", "19: C … D"]);

    let none = BTreeSet::new();
    assert_eq!(
        retire_unplannable(&pool, "bus", &none, 30)
            .await
            .expect("retire"),
        0,
        "answered today"
    );
    sqlx::query("UPDATE bus_route_cache SET computed_at = DATE_SUB(NOW(), INTERVAL 40 DAY)")
        .execute(&pool)
        .await
        .expect("age the row");
    let planned = BTreeSet::from([tile_key(&TILE)]);
    assert_eq!(
        retire_unplannable(&pool, "bus", &planned, 30)
            .await
            .expect("retire"),
        0,
        "its tile is planned"
    );
    assert_eq!(
        retire_unplannable(&pool, "bus", &none, 30)
            .await
            .expect("retire"),
        1
    );
    assert!(buses(&pool, 0).await.is_empty());
    assert_eq!(buses(&pool, 1).await, ["38: A … B", "19: C … D"]);
}
