// Run ignored against a disposable loopback TS3. Provide the parent, child,
// sibling and restricted channel IDs. Put the restricted channel under the
// parent and give it higher subscribe power than the test identity.
// With OPENTS_TEST_SUB_RESTART set, restart the fixture on CHECKPOINT restart.
use opents_core::{generate_identity, Room, Session, Snapshot, SubscriptionFailure};
use std::time::Duration;

async fn wait_for(session: &Session, predicate: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if predicate(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("subscription state did not arrive")
}

fn room(snapshot: &Snapshot, id: u64) -> Option<&Room> {
    snapshot.rooms.iter().find(|room| room.id == id)
}

fn configured_room(name: &str) -> u64 {
    std::env::var(name)
        .expect("specify the fixture channel ID")
        .parse()
        .expect("fixture channel ID must be numeric")
}

#[tokio::test]
#[ignore = "needs a disposable TS3 with parent, child, sibling and restricted channels"]
async fn subscription_visibility_and_scope() {
    let address = std::env::var("OPENTS_TEST_SERVER").expect("specify an isolated test server");
    assert!(
        address.starts_with("127.0.0.1:"),
        "this test requires a loopback fixture"
    );
    let parent = configured_room("OPENTS_TEST_SUB_PARENT");
    let child = configured_room("OPENTS_TEST_SUB_CHILD");
    let sibling = configured_room("OPENTS_TEST_SUB_SIBLING");
    let restricted = configured_room("OPENTS_TEST_SUB_RESTRICTED");
    let watcher = Session::new(
        address.clone(),
        "OTS-sub-watcher".into(),
        generate_identity(),
        None,
    );
    let remote = Session::new(address, "OTS-sub-remote".into(), generate_identity(), None);
    let remote_name = "OTS-sub-remote";
    wait_for(&remote, |snapshot| room(snapshot, child).is_some()).await;
    assert!(remote.join_channel(child, String::new()).await.is_none());

    let sees_remote = |snapshot: &Snapshot| {
        room(snapshot, child)
            .is_some_and(|room| room.members.iter().any(|name| name == remote_name))
    };
    let first = wait_for(&watcher, |snapshot| {
        [parent, child, sibling]
            .iter()
            .all(|&id| room(snapshot, id).is_some_and(|room| room.subscribed))
            && sees_remote(snapshot)
    })
    .await;
    let generation = first.audio_generation;
    let lobby = first.current_channel.expect("fixture lobby");
    let change = |id, subtree, subscribed| {
        watcher.change_channel_subscription(id, subtree, subscribed, generation)
    };

    assert_eq!(change(parent, false, false).await, None);
    wait_for(&watcher, |snapshot| {
        room(snapshot, parent).is_some_and(|room| !room.subscribed) && sees_remote(snapshot)
    })
    .await;

    assert_eq!(change(parent, true, false).await, None);
    wait_for(&watcher, |snapshot| {
        room(snapshot, child).is_some_and(|room| !room.subscribed && room.members.is_empty())
            && room(snapshot, sibling).is_some_and(|room| room.subscribed)
    })
    .await;

    let denied = change(parent, true, true).await;
    assert!(
        matches!(
            denied,
            Some(SubscriptionFailure::PermissionDenied { .. } | SubscriptionFailure::NotConfirmed)
        ),
        "a protected descendant must report failure: {denied:?}"
    );
    wait_for(&watcher, |snapshot| {
        room(snapshot, parent).is_some_and(|room| room.subscribed)
            && sees_remote(snapshot)
            && room(snapshot, restricted).is_some_and(|room| !room.subscribed)
    })
    .await;

    assert_eq!(change(child, false, false).await, None);
    wait_for(&watcher, |snapshot| !sees_remote(snapshot)).await;
    assert!(watcher.join_channel(child, String::new()).await.is_none());
    assert_eq!(change(parent, true, false).await, None);
    wait_for(&watcher, |snapshot| {
        snapshot.current_channel == Some(child) && sees_remote(snapshot)
    })
    .await;
    assert!(watcher.join_channel(lobby, String::new()).await.is_none());
    wait_for(&watcher, |snapshot| {
        snapshot.current_channel == Some(lobby)
            && room(snapshot, child)
                .is_some_and(|room| !room.subscribed && room.member_details.is_empty())
    })
    .await;

    // Re-subscribe to the subtree while visiting the previously excluded child.
    // Its subscription should remain after leaving, once visibility is no longer implicit.
    assert!(watcher.join_channel(child, String::new()).await.is_none());
    assert!(change(parent, true, true).await.is_some());
    assert!(watcher.join_channel(lobby, String::new()).await.is_none());
    wait_for(&watcher, |snapshot| {
        snapshot.current_channel == Some(lobby)
            && room(snapshot, child).is_some_and(|room| room.subscribed)
            && sees_remote(snapshot)
    })
    .await;

    assert_eq!(change(child, false, false).await, None);
    assert_eq!(change(child, false, true).await, None);
    wait_for(&watcher, sees_remote).await;
    assert_eq!(
        watcher
            .change_channel_subscription(child, false, false, generation + 1)
            .await,
        Some(SubscriptionFailure::Interrupted)
    );
    assert!(
        watcher
            .snapshot()
            .rooms
            .iter()
            .find(|room| room.id == child)
            .unwrap()
            .subscribed
    );
    println!("subscribe all, independent channel, subtree with a rejected descendant, current-channel visibility, resubscribe, and stale-generation guard passed");

    if std::env::var_os("OPENTS_TEST_SUB_RESTART").is_some() {
        assert_eq!(change(parent, true, false).await, None);
        wait_for(&watcher, |snapshot| {
            room(snapshot, parent).is_some_and(|room| !room.subscribed)
                && room(snapshot, child).is_some_and(|room| !room.subscribed)
        })
        .await;
        println!("CHECKPOINT restart");
        let reconnect_state = |snapshot: &Snapshot| {
            snapshot.audio_generation > generation
                && !snapshot.reconnecting
                && room(snapshot, parent).is_some_and(|room| !room.subscribed)
                && room(snapshot, child).is_some_and(|room| !room.subscribed)
                && room(snapshot, sibling).is_some_and(|room| room.subscribed)
        };
        wait_for(&watcher, reconnect_state).await;
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert!(reconnect_state(&watcher.snapshot()));
        println!("confirmed manual exceptions and default subscriptions survive TS3 reconnect");
    }
    watcher.disconnect();
    remote.disconnect();
}
