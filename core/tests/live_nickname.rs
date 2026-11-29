// Run against a disposable loopback TS3 server with OPENTS_TEST_SERVER, OPENTS_TEST_QUERY,
// and OPENTS_TEST_QUERY_PASSWORD set: cargo test --test live_nickname -- --ignored --nocapture.
use opents_core::{generate_identity, RoomMember, Session, Snapshot};
use std::{net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpStream,
};

async fn wait_for(session: &Session, check: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(25), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if check(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("TS3 state did not reach the expected value")
}

fn member<'a>(snapshot: &'a Snapshot, uid: &str) -> Option<&'a RoomMember> {
    snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.uid.as_deref() == Some(uid))
}

async fn query(connection: &mut BufReader<TcpStream>, command: &str) {
    tokio::time::sleep(Duration::from_millis(1100)).await;
    let stream = connection.get_mut();
    stream.write_all(command.as_bytes()).await.unwrap();
    stream.write_all(b"\n").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let mut line = String::new();
            assert_ne!(connection.read_line(&mut line).await.unwrap(), 0);
            let line = line.trim();
            if line.starts_with("error id=") {
                assert!(line.starts_with("error id=0 "), "{line}");
                break;
            }
        }
    })
    .await
    .expect("TS3 Query command timed out");
}

#[tokio::test]
#[ignore = "restarts the virtual server in a disposable TS3 instance"]
async fn nickname_confirmed_and_retained_on_reconnect() {
    const INITIAL: &str = "Nickname QA Sender";
    const OBSERVER: &str = "Nickname QA Observer";
    const RENAMED: &str = "改名 QA | \\";
    let address: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let query_address: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(address.ip().is_loopback() && query_address.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));
    let mut connection = BufReader::new(TcpStream::connect(query_address).await.unwrap());
    query(&mut connection, &format!("login serveradmin {password}")).await;

    let connect =
        |name: &str| Session::new(address.to_string(), name.into(), generate_identity(), None);
    let sender = connect(INITIAL);
    let observer = connect(OBSERVER);
    let before = wait_for(&sender, |s| member(s, &s.identity_uid).is_some()).await;
    let sender_uid = &before.identity_uid;
    let generation = before.audio_generation;
    let observer_uid = wait_for(&observer, |s| member(s, sender_uid).is_some())
        .await
        .identity_uid;
    assert_eq!(
        sender
            .change_nickname(" \n\t ".into(), generation)
            .await
            .as_deref(),
        Some("Enter a nickname.")
    );
    assert_eq!(
        sender
            .change_nickname("stale".into(), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );
    assert_eq!(
        sender
            .change_nickname(format!(" {RENAMED} "), generation)
            .await,
        None
    );
    assert_eq!(
        member(&sender.snapshot(), sender_uid).unwrap().name,
        RENAMED
    );
    wait_for(&observer, |s| {
        member(s, sender_uid).is_some_and(|m| m.name == RENAMED)
    })
    .await;

    assert_eq!(
        sender
            .change_nickname("x".repeat(1024), generation)
            .await
            .as_deref(),
        Some("The server rejected the nickname length.")
    );
    assert_eq!(
        member(&sender.snapshot(), sender_uid).unwrap().name,
        RENAMED
    );
    assert_eq!(
        member(&observer.snapshot(), sender_uid).unwrap().name,
        RENAMED
    );
    assert_eq!(
        member(&observer.snapshot(), &observer_uid).unwrap().name,
        OBSERVER
    );
    println!("Sender and observer agree after acknowledged nickname and server rejection");

    query(&mut connection, "use sid=0").await;
    query(&mut connection, "serverstop sid=1").await;
    wait_for(&sender, |s| {
        s.reconnecting && s.audio_generation > generation
    })
    .await;
    query(&mut connection, "serverstart sid=1").await;
    wait_for(&sender, |s| {
        !s.reconnecting
            && s.audio_generation > generation
            && member(s, sender_uid).is_some_and(|m| m.name == RENAMED)
    })
    .await;
    let after = wait_for(&observer, |s| {
        !s.reconnecting && member(s, sender_uid).is_some_and(|m| m.name == RENAMED)
    })
    .await;
    assert_eq!(member(&after, &observer_uid).unwrap().name, OBSERVER);
    assert_eq!(
        sender
            .change_nickname("stale".into(), generation)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );
    println!("After virtual server restart the same identity retained the confirmed nickname");
    sender.disconnect();
    observer.disconnect();
}
