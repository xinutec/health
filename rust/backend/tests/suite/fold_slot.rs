//! The fold slot: one day folds at a time per process.

use backend::routes::velocity::{fold_slot, fold_slot_free};

/// The slot is the process's, and other tests fold days: "free" is only
/// observable while this test holds it, and its return by taking it again.
#[tokio::test]
async fn there_is_exactly_one_fold_slot() {
    let held = fold_slot().await;
    assert!(!fold_slot_free(), "a fold in flight takes the only slot");
    drop(held);
    let again = tokio::time::timeout(std::time::Duration::from_secs(60), fold_slot())
        .await
        .expect("the slot returns when the fold ends");
    drop(again);
}

#[tokio::test]
async fn a_second_fold_waits_for_the_first() {
    let first = fold_slot().await;
    let second = tokio::spawn(async { drop(fold_slot().await) });
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(
        !second.is_finished(),
        "the second fold is still queued behind the first"
    );
    drop(first);
    tokio::time::timeout(std::time::Duration::from_secs(5), second)
        .await
        .expect("the queued fold ran once the slot freed")
        .expect("the queued fold did not panic");
}

/// A request dropped mid-fold leaves the slot held until the fold's work ends:
/// that work runs on a thread the drop cannot stop, and a slot freed early
/// lets a second fold in beside it.
#[tokio::test]
async fn a_dropped_request_leaves_the_slot_held_until_the_work_ends() {
    use backend::routes::velocity::in_fold_slot;
    let (finish, finished) = tokio::sync::oneshot::channel::<()>();
    let request = tokio::spawn(in_fold_slot(async move {
        // A dropped sender ends the work too; either way it is over.
        let _ = finished.await;
        Ok::<_, anyhow::Error>(())
    }));
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    request.abort();
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    assert!(!fold_slot_free(), "the work still holds the slot");
    finish.send(()).unwrap();
    let again = tokio::time::timeout(std::time::Duration::from_secs(5), fold_slot())
        .await
        .expect("the slot returns once the work ends");
    drop(again);
}
