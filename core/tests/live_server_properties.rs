//! Changes a disposable loopback TS3 server. Run with OPENTS_TEST_SERVER,
//! OPENTS_TEST_QUERY and OPENTS_TEST_QUERY_PASSWORD, and pass --ignored.
use opents_core::{generate_identity, ServerPropertyPatch, Session, Snapshot};
use std::{
    io::{BufRead, BufReader, Write},
    net::{SocketAddr, TcpStream},
    time::Duration,
};

fn query(stream: &mut BufReader<TcpStream>, command: &str) -> String {
    writeln!(stream.get_mut(), "{command}").unwrap();
    let mut result = String::new();
    loop {
        let mut line = String::new();
        assert_ne!(stream.read_line(&mut line).unwrap(), 0);
        let line = line.trim();
        if let Some(status) = line.strip_prefix("error id=") {
            assert!(
                status.starts_with("0 "),
                "Query denied a fixture operation: {status}"
            );
            return result;
        }
        result.push_str(line);
        result.push('\n');
    }
}

async fn wait_for(session: &Session, condition: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if condition(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("Timed out waiting for the isolated server")
}

#[tokio::test]
#[ignore = "edits the properties of a disposable TS3 server"]
async fn reads_and_edits_only_the_requested_properties() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let control: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && control.ip().is_loopback());
    let tcp = TcpStream::connect(control).unwrap();
    tcp.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut stream = BufReader::new(tcp);
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(!password
        .chars()
        .any(|c| c.is_whitespace() || matches!(c, '\\' | '|')));
    query(&mut stream, &format!("login serveradmin {password}"));
    query(&mut stream, "use sid=1");
    query(
        &mut stream,
        r"serveredit virtualserver_name=Property-QA virtualserver_welcomemessage=Before\sQA virtualserver_maxclients=32",
    );

    let actor = Session::new(
        voice.to_string(),
        "PropertyEditorQA".into(),
        generate_identity(),
        None,
    );
    let connected = wait_for(&actor, |snapshot| snapshot.current_channel.is_some()).await;
    let generation = connected.audio_generation;
    let dbid = connected
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id;
    let rename = || ServerPropertyPatch {
        name: Some("修改 | QA".into()),
        welcome_message: None,
        max_clients: None,
    };
    let denied =
        |error: Option<String>| error.is_some_and(|text| text.contains("Server denied permission"));

    let unprivileged = actor.read_server_properties(generation).await;
    if let Some(properties) = unprivileged.properties {
        assert_eq!(properties.name, "Property-QA");
    } else {
        assert!(
            denied(unprivileged.error.clone()),
            "{:?}",
            unprivileged.error
        );
    }
    assert!(denied(
        actor.edit_server_properties(rename(), generation).await
    ));

    for permission in ["b_virtualserver_info_view", "b_virtualserver_modify_name"] {
        query(
            &mut stream,
            &format!("clientaddperm cldbid={dbid} permsid={permission} permvalue=1 permskip=0"),
        );
    }
    let initial = actor.read_server_properties(generation).await;
    assert_eq!(initial.error, None);
    let initial = initial.properties.unwrap();
    assert_eq!(initial.name, "Property-QA");
    assert_eq!(initial.welcome_message, "Before QA");
    assert_eq!(initial.max_clients, 32);
    assert_eq!(
        actor
            .edit_server_properties(rename(), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );
    assert_eq!(
        actor.edit_server_properties(rename(), generation).await,
        None
    );
    wait_for(&actor, |snapshot| snapshot.server == "修改 | QA").await;
    let server = query(&mut stream, "serverinfo");
    assert!(server.contains(r"virtualserver_name=修改\s\p\sQA "));
    assert!(server.contains(r"virtualserver_welcomemessage=Before\sQA "));
    assert!(server.contains("virtualserver_maxclients=32 "));
    let change_other = |message: &str| ServerPropertyPatch {
        name: None,
        welcome_message: Some(message.into()),
        max_clients: Some(28),
    };
    assert!(denied(
        actor
            .edit_server_properties(change_other("Forbidden"), generation)
            .await
    ));
    for permission in [
        "b_virtualserver_modify_welcomemessage",
        "b_virtualserver_modify_maxclients",
    ] {
        query(
            &mut stream,
            &format!("clientaddperm cldbid={dbid} permsid={permission} permvalue=1 permskip=0"),
        );
    }
    assert_eq!(
        actor
            .edit_server_properties(change_other("欢迎\nLine 2 | QA"), generation)
            .await,
        None
    );
    let updated = actor.read_server_properties(generation).await;
    assert_eq!(updated.error, None);
    let updated = updated.properties.unwrap();
    assert_eq!(updated.name, "修改 | QA");
    assert_eq!(updated.welcome_message, "欢迎\nLine 2 | QA");
    assert_eq!(updated.max_clients, 28);
    let server = query(&mut stream, "serverinfo");
    assert!(server.contains(r"virtualserver_welcomemessage=欢迎\nLine\s2\s\p\sQA "));
    assert!(server.contains("virtualserver_maxclients=28 "));
    assert_eq!(
        actor
            .edit_server_properties(change_other(""), generation)
            .await,
        None
    );
    assert!(actor
        .read_server_properties(generation)
        .await
        .properties
        .unwrap()
        .welcome_message
        .is_empty());
    query(&mut stream, "serveredit virtualserver_name=Property-QA virtualserver_welcomemessage virtualserver_maxclients=32");
}
