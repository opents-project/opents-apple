//! Run only against a disposable loopback TS3 instance with an empty temporary-password list.
//! Supply OPENTS_TEST_SERVER, OPENTS_TEST_QUERY and OPENTS_TEST_QUERY_PASSWORD, then run
//! cargo test --test live_temporary_passwords -- --ignored.
use opents_core::{generate_identity, LoginOptions, Session, Snapshot};
use std::io::{BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

fn query(stream: &mut BufReader<TcpStream>, command: &str) -> String {
    writeln!(stream.get_mut(), "{command}").unwrap();
    let mut rows = String::new();
    loop {
        let mut line = String::new();
        assert_ne!(
            stream.read_line(&mut line).unwrap(),
            0,
            "Query closed early"
        );
        let line = line.trim();
        if let Some(status) = line.strip_prefix("error id=") {
            assert!(
                status.starts_with("0 "),
                "Query rejected a fixture command: {status}"
            );
            return rows;
        }
        rows.push_str(line);
        rows.push('\n');
    }
}

fn denied_by_permission(error: Option<String>) -> bool {
    error.is_some_and(|message| message.starts_with("Server denied permission"))
}

async fn wait_for(session: &Session, condition: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let snapshot = session.snapshot();
            if condition(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("Timed out waiting for isolated TS3 state")
}

#[tokio::test]
#[ignore = "changes authentication settings on a disposable loopback TS3 instance"]
async fn temporary_passwords_can_be_listed_used_and_revoked() {
    const TEMP_PASSWORD: &str = "temporary QA | test";
    const DESCRIPTION: &str = "临时访客 | guest";
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let control: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && control.ip().is_loopback());
    let stream = TcpStream::connect(control).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let mut control = BufReader::new(stream);
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    query(&mut control, &format!("login serveradmin {password}"));
    query(&mut control, "use sid=1");

    let connect = |name: &str, server_password: &str| {
        Session::with_login_options(
            voice.to_string(),
            name.into(),
            generate_identity(),
            None,
            LoginOptions {
                server_password: server_password.into(),
                ..Default::default()
            },
        )
    };
    let actor = connect("TempPassOperator", "");
    let actor_snapshot = wait_for(&actor, |snap| snap.current_channel.is_some()).await;
    // TeamSpeak temporarily blocks bursts of new connections from the same host.
    tokio::time::sleep(Duration::from_secs(3)).await;
    let guest = connect("TempPassUnprivileged", "");
    let guest_generation = wait_for(&guest, |snap| snap.current_channel.is_some())
        .await
        .audio_generation;
    let generation = actor_snapshot.audio_generation;
    let actor_db_id = actor_snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.is_self)
        .unwrap()
        .database_id;

    assert!(denied_by_permission(
        guest
            .list_temporary_server_passwords(guest_generation)
            .await
            .error
    ));
    assert!(denied_by_permission(
        guest
            .create_temporary_server_password(
                "rejected".into(),
                String::new(),
                60,
                0,
                String::new(),
                guest_generation,
            )
            .await
    ));
    query(&mut control, &format!("clientaddperm cldbid={actor_db_id} permsid=b_virtualserver_modify_temporary_passwords permvalue=1 permskip=0"));
    let empty = actor.list_temporary_server_passwords(generation).await;
    assert!(empty.error.is_none(), "{:?}", empty.error);
    assert!(empty.passwords.is_empty());

    let target = query(&mut control, "channelcreate channel_name=Protected-QA channel_flag_permanent=1 channel_password=channel-qa");
    let channel_id = target
        .trim()
        .strip_prefix("cid=")
        .unwrap()
        .parse::<u64>()
        .unwrap();
    query(&mut control, "serveredit virtualserver_password=primary-qa");
    let created = actor
        .create_temporary_server_password(
            TEMP_PASSWORD.into(),
            DESCRIPTION.into(),
            120,
            channel_id,
            "channel-qa".into(),
            generation,
        )
        .await;
    assert_eq!(created, None);
    let listed = actor.list_temporary_server_passwords(generation).await;
    assert_eq!(listed.error, None);
    assert_eq!(listed.passwords.len(), 1);
    let row = &listed.passwords[0];
    assert_eq!(row.creator, "TempPassOperator");
    assert_eq!(row.channel_id, channel_id);
    assert!(row.password == TEMP_PASSWORD);
    assert_eq!(row.description, DESCRIPTION);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    assert!((now + 100..=now + 125).contains(&row.expires_at));
    assert!(query(&mut control, "servertemppasswordlist").contains(&format!("tcid={channel_id}")));

    tokio::time::sleep(Duration::from_secs(3)).await;
    let visitor = connect("TempPassVisitor", TEMP_PASSWORD);
    wait_for(&visitor, |snap| snap.current_channel == Some(channel_id)).await;
    assert!(denied_by_permission(
        guest
            .revoke_temporary_server_password(TEMP_PASSWORD.into(), guest_generation)
            .await
    ));
    assert_eq!(
        actor
            .revoke_temporary_server_password(TEMP_PASSWORD.into(), generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted"),
    );
    assert_eq!(
        actor
            .revoke_temporary_server_password(TEMP_PASSWORD.into(), generation)
            .await,
        None
    );
    let empty = actor.list_temporary_server_passwords(generation).await;
    assert!(empty.error.is_none() && empty.passwords.is_empty());

    tokio::time::sleep(Duration::from_secs(3)).await;
    let primary = connect("TempPassControl", "primary-qa");
    wait_for(&primary, |snap| snap.current_channel.is_some()).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    let denied = connect("TempPassRevokedVisitor", TEMP_PASSWORD);
    let disconnected = wait_for(&denied, |snap| snap.error.is_some()).await;
    assert!(
        matches!(
            disconnected.error.as_deref(),
            Some(
                "Server refused connection: ServerInvalidPassword"
                    | "Server refused connection: ConnectFailedBanned"
            )
        ),
        "{:?}",
        disconnected.error
    );
    assert!(disconnected.current_channel.is_none());
    assert_eq!(visitor.snapshot().current_channel, Some(channel_id));
    query(&mut control, "serveredit virtualserver_password");
    query(
        &mut control,
        &format!("channeldelete cid={channel_id} force=1"),
    );
}
