// Set OPENTS_TEST_SERVER to a disposable loopback TS3 voice endpoint and run
// cargo test --test live_away_status -- --ignored --nocapture.
use opents_core::{generate_identity, Session, Snapshot};
use std::net::SocketAddr;
use std::time::Duration;

async fn wait_for(session: &Session, check: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let snapshot = session.snapshot();
            if check(&snapshot) {
                return snapshot;
            }
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("TS3 state did not reach the expected value")
}

fn away<'a>(snapshot: &'a Snapshot, name: &str) -> Option<Option<&'a str>> {
    snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.name == name)
        .map(|member| member.away_message.as_deref())
}

#[tokio::test]
#[ignore = "requires a disposable loopback TS3 instance"]
async fn away_status_round_trip() {
    const SENDER: &str = "Away QA Sender";
    const OBSERVER: &str = "Away QA Observer";
    let address: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    assert!(address.ip().is_loopback());
    let connect =
        |name: &str| Session::new(address.to_string(), name.into(), generate_identity(), None);
    let sender = connect(SENDER);
    let observer = connect(OBSERVER);
    let sender_ready = wait_for(&sender, |s| away(s, SENDER) == Some(None)).await;
    wait_for(&observer, |s| {
        away(s, SENDER) == Some(None) && away(s, OBSERVER) == Some(None)
    })
    .await;
    let generation = sender_ready.audio_generation;
    assert_eq!(
        sender
            .set_away(Some("stale".into()), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );

    for reason in [Some(""), Some("稍后 / back | soon"), Some("新原因")] {
        assert_eq!(
            sender.set_away(reason.map(str::to_owned), generation).await,
            None
        );
        for session in [&sender, &observer] {
            wait_for(session, |s| away(s, SENDER) == Some(reason)).await;
        }
        assert_eq!(away(&observer.snapshot(), OBSERVER), Some(None));
    }
    let rejection = sender.set_away(Some("x".repeat(1024)), generation).await;
    assert_eq!(rejection.as_deref(), Some("ParameterInvalidSize"));
    for session in [&sender, &observer] {
        assert_eq!(away(&session.snapshot(), SENDER), Some(Some("新原因")));
    }

    assert_eq!(sender.set_away(None, generation).await, None);
    for session in [&sender, &observer] {
        wait_for(session, |s| away(s, SENDER) == Some(None)).await;
    }
    sender.disconnect();
    observer.disconnect();
}
