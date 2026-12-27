//! What the database refuses it refuses again, however often it is sent. So the answer is
//! not a 5xx, which a program that keeps its work for later sends again for ever.

use std::borrow::Cow;
use std::error::Error;
use std::fmt;

use axum::response::IntoResponse;
use backend::error::AppError;
use sqlx::error::{DatabaseError, ErrorKind};

/// MariaDB's answer, by its SQLSTATE: the backend's tests have no server to ask.
#[derive(Debug)]
struct Refusal(&'static str);

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.0)
    }
}

impl Error for Refusal {}

impl DatabaseError for Refusal {
    fn message(&self) -> &str {
        self.0
    }
    fn code(&self) -> Option<Cow<'_, str>> {
        Some(Cow::Borrowed(self.0))
    }
    fn as_error(&self) -> &(dyn Error + Send + Sync + 'static) {
        self
    }
    fn as_error_mut(&mut self) -> &mut (dyn Error + Send + Sync + 'static) {
        self
    }
    fn into_error(self: Box<Self>) -> Box<dyn Error + Send + Sync + 'static> {
        self
    }
    fn kind(&self) -> ErrorKind {
        ErrorKind::Other
    }
}

#[test]
fn data_the_database_refuses_is_the_senders_to_change() {
    for (state, status) in [
        ("22001", 400), // a text too long for its column
        ("22003", 400), // a number out of its range
        ("01000", 400), // no value of an ENUM
        ("23000", 400), // a constraint
        ("42S02", 500), // no such table
        ("40001", 500), // a deadlock, which another try may not meet
    ] {
        let e = sqlx::Error::Database(Box::new(Refusal(state)));
        let e = anyhow::Error::from(e).context("saving");
        let answer = AppError::from(e).into_response();
        assert_eq!(answer.status().as_u16(), status, "{state}");
    }
}
