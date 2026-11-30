// Run against a disposable loopback TS3 server. Supply OPENTS_TEST_SERVER,
// OPENTS_TEST_PRIVILEGE_KEY (a fresh one-time key) and OPENTS_TEST_EXPECTED_GROUP.
use opents_core::{generate_identity, Session, Snapshot};
use std::{net::SocketAddr, time::Duration};

async fn wait_for(session: &Session, check: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let snapshot = session.snapshot();
            assert!(
                snapshot.error.is_none(),
                "The temporary client failed to connect"
            );
            if check(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("The expected client state did not arrive")
}

#[tokio::test]
#[ignore = "uses a one-time key from an isolated TS3 server"]
async fn privilege_key_is_consumed_only_on_the_current_connection() {
    let address: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    assert!(address.ip().is_loopback());
    let key = std::env::var("OPENTS_TEST_PRIVILEGE_KEY").unwrap();
    let group: u64 = std::env::var("OPENTS_TEST_EXPECTED_GROUP")
        .unwrap()
        .parse()
        .unwrap();
    let session = Session::new(
        address.to_string(),
        "Privilege Key QA".into(),
        generate_identity(),
        None,
    );
    let generation = wait_for(&session, |snapshot| snapshot.current_channel.is_some())
        .await
        .audio_generation;
    let has_group = |snapshot: &Snapshot| {
        snapshot
            .rooms
            .iter()
            .flat_map(|room| &room.member_details)
            .any(|member| {
                member.is_self && member.server_groups.iter().any(|entry| entry.id == group)
            })
    };
    assert!(!has_group(&session.snapshot()));
    assert_eq!(
        session
            .redeem_privilege_key(key.clone(), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );
    assert_eq!(
        session
            .redeem_privilege_key("two keys".into(), generation)
            .await
            .as_deref(),
        Some("Enter a single privilege key.")
    );
    assert_eq!(
        session
            .redeem_privilege_key(format!(" {key}\n"), generation)
            .await,
        None
    );
    wait_for(&session, has_group).await;
    assert_eq!(
        session
            .redeem_privilege_key(key, generation)
            .await
            .as_deref(),
        Some("This privilege key is invalid or has already been used.")
    );
    session.disconnect();
}
