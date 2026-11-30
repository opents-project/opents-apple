// Run against a disposable loopback TS3 server. Supply OPENTS_TEST_SERVER,
// OPENTS_TEST_PRIVILEGE_KEY (a fresh one-time key) and OPENTS_TEST_EXPECTED_GROUP.
use opents_core::{generate_identity, GroupKind, Session, Snapshot};
use std::{
    io::{BufRead, BufReader, Write},
    net::{SocketAddr, TcpStream},
    time::Duration,
};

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

fn query(stream: &mut BufReader<TcpStream>, command: &str) -> String {
    writeln!(stream.get_mut(), "{command}").unwrap();
    let mut rows = String::new();
    loop {
        let mut line = String::new();
        assert_ne!(stream.read_line(&mut line).unwrap(), 0);
        let line = line.trim();
        if let Some(status) = line.strip_prefix("error id=") {
            assert!(
                status.starts_with("0 ") || status.starts_with("1281 "),
                "ServerQuery rejected a fixture operation: {status}",
            );
            return rows;
        }
        rows.push_str(line);
        rows.push('\n');
    }
}

#[tokio::test]
#[ignore = "creates and revokes test keys on a disposable TS3 server"]
async fn manages_server_and_channel_privilege_keys() {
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
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));
    query(&mut stream, &format!("login serveradmin {password}"));
    query(&mut stream, "use sid=1");
    let server_group = query(&mut stream, "servergrouplist")
        .split('|')
        .find(|row| row.contains(" name=Normal type=1 "))
        .and_then(|row| row.split_whitespace().next())
        .and_then(|field| field.strip_prefix("sgid="))
        .unwrap()
        .parse::<u64>()
        .unwrap();
    let channel_group = query(&mut stream, "channelgrouplist")
        .split('|')
        .find(|row| row.contains(" name=Channel\\sAdmin type=1 "))
        .and_then(|row| row.split_whitespace().next())
        .and_then(|field| field.strip_prefix("cgid="))
        .unwrap()
        .parse::<u64>()
        .unwrap();
    let channel = query(
        &mut stream,
        "channelcreate channel_name=Privilege-QA channel_flag_permanent=1",
    )
    .trim()
    .strip_prefix("cid=")
    .unwrap()
    .parse::<u64>()
    .unwrap();
    let connect =
        |name: &str| Session::new(voice.to_string(), name.into(), generate_identity(), None);
    let actor = connect("KeyAdminQA");
    let connected = wait_for(&actor, |snapshot| snapshot.current_channel.is_some()).await;
    let generation = connected.audio_generation;
    let dbid = connected
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id;
    let denied = |error: Option<String>| {
        error.is_some_and(|reason| reason.contains("Server denied permission"))
    };
    assert!(denied(actor.list_privilege_keys(generation).await.error));
    assert!(denied(
        actor
            .create_privilege_key(
                GroupKind::Server,
                server_group,
                0,
                String::new(),
                generation
            )
            .await
            .error
    ));

    for (permission, value) in [
        ("b_virtualserver_token_list", 1),
        ("b_virtualserver_token_add", 1),
        ("b_virtualserver_token_delete", 1),
        ("i_group_member_add_power", 100),
    ] {
        query(
            &mut stream,
            &format!(
                "clientaddperm cldbid={dbid} permsid={permission} permvalue={value} permskip=0"
            ),
        );
    }
    assert_eq!(
        actor
            .create_privilege_key(
                GroupKind::Channel,
                channel_group,
                0,
                String::new(),
                generation
            )
            .await
            .error
            .as_deref(),
        Some("Invalid channel ID"),
    );
    let first = actor
        .create_privilege_key(
            GroupKind::Server,
            server_group,
            0,
            "合成 | server QA".into(),
            generation,
        )
        .await;
    assert_eq!(first.error, None);
    let first_key = first.key.expect("Server key returned");
    let second = actor
        .create_privilege_key(
            GroupKind::Channel,
            channel_group,
            channel,
            String::new(),
            generation,
        )
        .await;
    assert_eq!(second.error, None);
    let second_key = second.key.expect("Channel key returned");
    let listed = actor.list_privilege_keys(generation).await;
    assert_eq!(listed.error, None);
    assert!(listed.keys.iter().any(|row| row.key == first_key
        && matches!(row.kind, GroupKind::Server)
        && row.group_id == server_group
        && row.channel_id == 0
        && row.description == "合成 | server QA"
        && row.created_at > 0));
    assert!(listed.keys.iter().any(|row| row.key == second_key
        && matches!(row.kind, GroupKind::Channel)
        && row.group_id == channel_group
        && row.channel_id == channel
        && row.description.is_empty()));

    tokio::time::sleep(Duration::from_secs(3)).await;
    let guest = connect("KeyRecipientQA");
    let guest_connected = wait_for(&guest, |snapshot| snapshot.current_channel.is_some()).await;
    let guest_dbid = guest_connected
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id;
    assert!(denied(
        guest
            .revoke_privilege_key(second_key.clone(), guest_connected.audio_generation)
            .await
    ));
    assert_eq!(
        guest
            .redeem_privilege_key(first_key.clone(), guest_connected.audio_generation)
            .await,
        None
    );
    assert!(query(
        &mut stream,
        &format!("servergroupclientlist sgid={server_group}")
    )
    .split(|c: char| c == '|' || c.is_whitespace())
    .any(|field| field == format!("cldbid={guest_dbid}")));
    let remaining = actor.list_privilege_keys(generation).await;
    assert_eq!(remaining.error, None);
    assert!(!remaining.keys.iter().any(|row| row.key == first_key));
    assert!(remaining.keys.iter().any(|row| row.key == second_key));
    assert_eq!(
        actor
            .revoke_privilege_key(second_key.clone(), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted")
    );
    assert_eq!(
        actor
            .revoke_privilege_key(second_key.clone(), generation)
            .await,
        None
    );
    assert_eq!(
        guest
            .redeem_privilege_key(second_key, guest_connected.audio_generation)
            .await
            .as_deref(),
        Some("This privilege key is invalid or has already been used.")
    );
    assert!(!query(&mut stream, "privilegekeylist").contains(&format!("token_id2={channel} ")));
    let third = actor
        .create_privilege_key(
            GroupKind::Channel,
            channel_group,
            channel,
            "Channel redemption QA".into(),
            generation,
        )
        .await;
    assert_eq!(third.error, None);
    let third_key = third.key.expect("Channel key returned");
    assert_eq!(
        guest
            .redeem_privilege_key(third_key, guest_connected.audio_generation)
            .await,
        None,
    );
    assert!(!query(
        &mut stream,
        &format!("channelgroupclientlist cid={channel} cldbid={guest_dbid} cgid={channel_group}")
    )
    .is_empty());
    let remaining = actor.list_privilege_keys(generation).await;
    assert_eq!(remaining.error, None);
    assert!(remaining.keys.is_empty());
    query(&mut stream, &format!("channeldelete cid={channel} force=1"));
}
