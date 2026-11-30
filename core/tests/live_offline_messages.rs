// Uses a disposable loopback TS3 server. Set OPENTS_TEST_SERVER, OPENTS_TEST_QUERY,
// and OPENTS_TEST_QUERY_PASSWORD and run cargo test --test live_offline_messages -- --ignored.
use opents_core::{
    generate_identity, OfflineMessageAction as Action, OfflineMessageHeader as Header,
    OfflineMessageResponse as Response, Session, Snapshot,
};
use std::{net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpStream,
};

async fn ready(session: &Session) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if snapshot.current_channel.is_some() {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("TeamSpeak did not finish connecting")
}

async fn query(connection: &mut BufReader<TcpStream>, command: &str) -> String {
    connection
        .get_mut()
        .write_all(command.as_bytes())
        .await
        .unwrap();
    connection.get_mut().write_all(b"\n").await.unwrap();
    let output = tokio::time::timeout(Duration::from_secs(8), async {
        let mut response = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(connection.read_line(&mut line).await.unwrap(), 0);
            if line.trim().starts_with("error id=") {
                assert!(line.trim().starts_with("error id=0 "), "{}", line.trim());
                return response;
            }
            response.push_str(&line);
        }
    })
    .await
    .expect("TS3 Query command timed out");
    // Keep the disposable fixture below TS3's ServerQuery rate limit.
    tokio::time::sleep(Duration::from_millis(1100)).await;
    output
}

async fn list(session: &Session, generation: u64) -> Vec<Header> {
    match session.offline_message(Action::List, generation).await {
        Response::Inbox { messages } => messages,
        reply => panic!("Expected inbox response, received {reply:?}"),
    }
}

#[tokio::test]
#[ignore = "uses native voice clients and a disposable TS3 server"]
async fn offline_delivery_is_persisted_and_scoped_to_the_recipient() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let control: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && control.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(!password.is_empty() && password.bytes().all(|byte| byte.is_ascii_alphanumeric()));

    let mut control = BufReader::new(TcpStream::connect(control).await.unwrap());
    query(&mut control, &format!("login serveradmin {password}")).await;
    query(&mut control, "use sid=1").await;
    // The default TS3 client flood limit also counts login and subscription traffic.
    // Allow a rapid test sequence only on this disposable virtual server.
    query(
        &mut control,
        "serveredit virtualserver_antiflood_points_needed_command_block=10000 virtualserver_antiflood_points_needed_ip_block=20000",
    )
    .await;
    let destination = voice.to_string();
    let recipient_key = generate_identity();
    let recipient = Session::new(
        destination.clone(),
        "Offline QA Recipient".into(),
        recipient_key.clone(),
        None,
    );
    let recipient_snapshot = ready(&recipient).await;
    assert!(list(&recipient, recipient_snapshot.audio_generation)
        .await
        .is_empty());
    recipient.disconnect();

    let sender = Session::new(
        destination.clone(),
        "Offline QA Sender".into(),
        generate_identity(),
        None,
    );
    let sender_snapshot = ready(&sender).await;
    let sender_data_id = sender_snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id;
    let generation = sender_snapshot.audio_generation;
    let subject = "離線 | QA";
    let text = "First line | second token\n簡體與繁體";
    let send = || Action::Send {
        recipient_uid: recipient_snapshot.identity_uid.clone(),
        subject: subject.into(),
        text: text.into(),
    };
    assert!(matches!(
        sender.offline_message(send(), generation + 1).await,
        Response::Failed { .. }
    ));
    query(&mut control, &format!("clientaddperm cldbid={sender_data_id} permsid=b_client_offline_textmessage_send permvalue=0 permskip=0")).await;
    let denied = sender.offline_message(send(), generation).await;
    assert!(
        matches!(denied, Response::PermissionDenied { .. }),
        "{denied:?}"
    );
    query(&mut control, &format!("clientaddperm cldbid={sender_data_id} permsid=b_client_offline_textmessage_send permvalue=1 permskip=0")).await;
    let clients = query(&mut control, "clientlist").await;
    assert!(
        !clients.contains("client_nickname=Offline\\sQA\\sRecipient"),
        "Recipient must be offline at send time"
    );
    assert_eq!(
        sender.offline_message(send(), generation).await,
        Response::Confirmed
    );
    assert!(list(&sender, generation).await.is_empty());

    let recipient = Session::new(
        destination,
        "Offline QA Recipient".into(),
        recipient_key,
        None,
    );
    let generation = ready(&recipient).await.audio_generation;
    let messages = list(&recipient, generation).await;
    assert_eq!(messages.len(), 1);
    let header = &messages[0];
    assert_eq!(header.subject, subject);
    assert_eq!(header.sender_uid, sender_snapshot.identity_uid);
    assert!(header.timestamp > 0 && !header.is_read);
    let id = header.id;
    let Response::Message { body } = recipient
        .offline_message(Action::Read { id }, generation)
        .await
    else {
        panic!("Expected offline message body");
    };
    assert_eq!(body.text, text);
    assert_eq!(body.subject, subject);
    assert_eq!(body.sender_uid, header.sender_uid);
    assert_eq!(
        recipient
            .offline_message(Action::MarkRead { id }, generation)
            .await,
        Response::Confirmed
    );
    assert!(list(&recipient, generation).await[0].is_read);
    assert_eq!(
        recipient
            .offline_message(Action::Delete { id }, generation)
            .await,
        Response::Confirmed
    );
    assert!(list(&recipient, generation).await.is_empty());
    println!("Native TS3 verified permission denial, send to offline UID, sender isolation, UTF-8/escaping, read flag, and delete");
}
