//! Rules that are SQL, against a real MariaDB: nothing else checks them.
//!
//! ⚠ Without a database these FAIL rather than skip: a skip would leave the SQL unchecked
//! and look green. The gate's row supplies a throwaway one (`HEALTH_TEST_DATABASE_URL`).

mod bus_routes;
mod learned_places;
mod phone_gps;
mod phone_silence;
mod rail_tracks;
mod stand_in;

use sqlx::pool::PoolConnection;
use sqlx::{MySql, MySqlPool};

/// A migrated database, for one test at a time: they share the tables, and each runs in a
/// process of its own. The database holds the lock, as long as the connection that took it.
async fn database() -> (MySqlPool, PoolConnection<MySql>) {
    let url = std::env::var("HEALTH_TEST_DATABASE_URL")
        .expect("HEALTH_TEST_DATABASE_URL names a throwaway MariaDB; the gate supplies one");
    let pool = backend::db::connect(&url).await.expect("connect");
    let mut turn = pool.acquire().await.expect("a connection");
    let mine: Option<i64> = sqlx::query_scalar("SELECT GET_LOCK('tests', 300)")
        .fetch_one(&mut *turn)
        .await
        .expect("lock");
    assert_eq!(mine, Some(1), "the other tests still hold the tables");
    backend::schema::migrate(&pool).await.expect("migrate");
    (pool, turn)
}
