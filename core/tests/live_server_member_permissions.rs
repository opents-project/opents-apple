//! Changes a disposable loopback TS3 server. Run with OPENTS_TEST_SERVER,
//! OPENTS_TEST_QUERY, OPENTS_TEST_QUERY_PASSWORD, and pass --ignored.
use opents_core::{generate_identity, DirectPermissionTarget, GroupPermission, Session, Snapshot};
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

fn own_database_id(snapshot: &Snapshot) -> u64 {
    snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id
}

#[tokio::test]
#[ignore = "changes two test members and a channel on a disposable TS3 server"]
async fn offline_members_and_editable_permission_scopes_round_trip() {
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

    let actor = Session::new(
        voice.to_string(),
        "PermissionEditorQA".into(),
        generate_identity(),
        None,
    );
    let connected = wait_for(&actor, |snapshot| snapshot.current_channel.is_some()).await;
    let generation = connected.audio_generation;
    let actor_id = own_database_id(&connected);
    let cid = connected.current_channel.unwrap();
    let subject = Session::new(
        voice.to_string(),
        "OfflinePermissionQA".into(),
        generate_identity(),
        None,
    );
    let connected = wait_for(&subject, |snapshot| snapshot.current_channel.is_some()).await;
    let dbid = own_database_id(&connected);
    subject.disconnect();
    wait_for(&actor, |snapshot| {
        !snapshot
            .rooms
            .iter()
            .flat_map(|room| &room.member_details)
            .any(|member| member.database_id == dbid)
    })
    .await;

    let denied = actor.list_server_members(0, generation).await;
    assert!(
        denied.error.is_some(),
        "guest unexpectedly listed the server database"
    );
    let denied = actor
        .set_direct_permission(
            DirectPermissionTarget::Client { database_id: dbid },
            GroupPermission {
                id: 221,
                name: None,
                value: 21,
                negated: false,
                skip: false,
            },
            generation,
        )
        .await;
    assert!(
        denied.error.is_some(),
        "guest unexpectedly edited member permissions"
    );

    query(
        &mut stream,
        &format!("servergroupaddclient sgid=6 cldbid={actor_id}"),
    );
    let members = actor.list_server_members(0, generation).await;
    assert_eq!(members.error, None);
    assert!(members
        .members
        .iter()
        .any(|member| member.database_id == dbid && member.name == "OfflinePermissionQA"));
    assert!(members
        .members
        .iter()
        .any(|member| member.database_id == actor_id && member.name == "PermissionEditorQA"));
    assert!(!members
        .members
        .iter()
        .any(|member| member.name.starts_with("ServerQuery")));

    let catalog = actor.permission_catalog(generation).await;
    assert_eq!(catalog.error, None);
    let talk_power = catalog
        .definitions
        .iter()
        .find(|permission| permission.name == "i_client_talk_power")
        .unwrap()
        .id;
    let grant = catalog
        .definitions
        .iter()
        .find(|permission| permission.name == "i_needed_modify_power_client_talk_power")
        .unwrap()
        .id;
    assert_eq!(grant, talk_power | 0x8000);

    let targets = [
        (
            DirectPermissionTarget::Client { database_id: dbid },
            format!("clientpermlist cldbid={dbid}"),
        ),
        (
            DirectPermissionTarget::Channel { channel_id: cid },
            format!("channelpermlist cid={cid}"),
        ),
        (
            DirectPermissionTarget::ChannelClient {
                channel_id: cid,
                database_id: dbid,
            },
            format!("channelclientpermlist cid={cid} cldbid={dbid}"),
        ),
    ];
    for (index, (target, readback)) in targets.into_iter().enumerate() {
        let expected = [(talk_power, 21 + index as i32), (grant, 34)];
        for (id, value) in expected {
            let result = actor
                .set_direct_permission(
                    target.clone(),
                    GroupPermission {
                        id,
                        name: None,
                        value,
                        negated: false,
                        skip: false,
                    },
                    generation,
                )
                .await;
            assert_eq!(result.error, None);
        }
        let result = actor
            .list_direct_permissions(target.clone(), generation)
            .await;
        assert_eq!(result.error, None);
        let read = query(&mut stream, &readback);
        for (id, value) in expected {
            assert!(result
                .permissions
                .iter()
                .any(|permission| permission.id == id && permission.value == value));
            assert!(read.contains(&format!("permid={id} permvalue={value} ")));
        }
        for (id, _) in expected {
            assert_eq!(
                actor
                    .remove_direct_permission(target.clone(), id, generation)
                    .await
                    .error,
                None
            );
        }
        let cleared = actor.list_direct_permissions(target, generation).await;
        assert_eq!(cleared.error, None);
        assert!(!cleared
            .permissions
            .iter()
            .any(|permission| permission.id == talk_power || permission.id == grant));
    }
    let stale = actor.list_server_members(0, generation + 1).await;
    assert_eq!(stale.error.as_deref(), Some("Connection interrupted"));
}
