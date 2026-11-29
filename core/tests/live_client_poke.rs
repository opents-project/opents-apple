// Run only against a disposable loopback TS3 instance.
// Supply OPENTS_TEST_SERVER, OPENTS_TEST_QUERY and OPENTS_TEST_QUERY_PASSWORD,
// then run cargo test --test live_client_poke -- --ignored --nocapture.
use opents_core::{generate_identity, ClientPoke, RoomMember, Session, Snapshot};
use std::io::{BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

fn query(stream: &mut BufReader<TcpStream>, command: &str) -> String {
    std::thread::sleep(Duration::from_millis(1100));
    writeln!(stream.get_mut(), "{command}").unwrap();
    let mut response = String::new();
    loop {
        let mut line = String::new();
        assert_ne!(stream.read_line(&mut line).unwrap(), 0);
        response.push_str(&line);
        if line.trim_start().starts_with("error id=") {
            return response;
        }
    }
}

fn find_member(snapshot: &Snapshot, name: &str) -> Option<RoomMember> {
    snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.name == name && member.uid.is_some())
        .cloned()
}

async fn wait_for<T>(mut poll: impl FnMut() -> Option<T>) -> T {
    tokio::time::timeout(Duration::from_secs(25), async {
        loop {
            if let Some(value) = poll() {
                return value;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("TS3 state timed out")
}

async fn expect_poke(session: &Session, generation: u64, message: &str) {
    let pokes: Vec<ClientPoke> = wait_for(|| {
        let pokes = session.take_pokes(generation);
        (!pokes.is_empty()).then_some(pokes)
    })
    .await;
    assert_eq!(pokes.len(), 1);
    assert_eq!(pokes[0].sender, "PokeQA Sender");
    assert_eq!(pokes[0].message, message);
}

#[tokio::test]
#[ignore = "changes temporary client permissions on a disposable loopback TS3 instance"]
async fn poke_round_trip() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let query_address: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && query_address.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));
    let stream = TcpStream::connect(query_address).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut stream = BufReader::new(stream);
    assert!(query(&mut stream, &format!("login serveradmin {password}")).contains("error id=0 "));
    assert!(query(&mut stream, "use sid=1").contains("error id=0 "));

    let connect =
        |name: &str| Session::new(voice.to_string(), name.into(), generate_identity(), None);
    let sender = connect("PokeQA Sender");
    let recipient = connect("PokeQA Recipient");
    let bystander = connect("PokeQA Bystander");
    let peer = wait_for(|| find_member(&sender.snapshot(), "PokeQA Recipient")).await;
    let self_member = wait_for(|| find_member(&sender.snapshot(), "PokeQA Sender")).await;
    wait_for(|| find_member(&recipient.snapshot(), "PokeQA Sender")).await;
    wait_for(|| find_member(&bystander.snapshot(), "PokeQA Sender")).await;
    let send_generation = sender.snapshot().audio_generation;
    let receive_generation = recipient.snapshot().audio_generation;
    let uid = peer.uid.clone().unwrap();
    let message = "Poke QA 戳一戳 / | \\";

    assert_eq!(
        sender
            .send_poke(
                peer.client_id,
                self_member.uid.clone().unwrap(),
                message.into(),
                send_generation
            )
            .await
            .as_deref(),
        Some("The recipient is no longer available.")
    );
    assert_eq!(
        sender
            .send_poke(
                self_member.client_id,
                self_member.uid.unwrap(),
                message.into(),
                send_generation
            )
            .await
            .as_deref(),
        Some("The recipient is no longer available.")
    );
    assert_eq!(
        sender
            .send_poke(
                peer.client_id,
                uid.clone(),
                message.into(),
                send_generation + 1
            )
            .await
            .as_deref(),
        Some("Connection interrupted")
    );

    for text in [message, ""] {
        assert_eq!(
            sender
                .send_poke(peer.client_id, uid.clone(), text.into(), send_generation)
                .await,
            None
        );
        expect_poke(&recipient, receive_generation, text).await;
        tokio::time::sleep(Duration::from_millis(1100)).await;
    }
    eprintln!("Received one poke per server acknowledgment, including a no-message poke");

    let permission = query(
        &mut stream,
        &format!(
            "clientaddperm cldbid={} permsid=i_client_needed_poke_power permvalue=75 permskip=0",
            peer.database_id
        ),
    );
    assert!(permission.contains("error id=0 "), "{permission}");
    assert_eq!(
        sender
            .send_poke(peer.client_id, uid, "Denied poke".into(), send_generation)
            .await
            .as_deref(),
        Some("You lack permission to poke this member.")
    );
    tokio::time::sleep(Duration::from_millis(500)).await;
    for session in [&sender, &recipient, &bystander] {
        assert!(session
            .take_pokes(session.snapshot().audio_generation)
            .is_empty());
        assert!(session.take_chat().is_empty());
        session.disconnect();
    }
    eprintln!(
        "Denied/stale/self pokes never arrived, and no poke appeared in chat or on another client"
    );
}
