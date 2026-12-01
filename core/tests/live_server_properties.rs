//! Changes a disposable loopback TS3 server. Run with OPENTS_TEST_SERVER,
//! OPENTS_TEST_QUERY and OPENTS_TEST_QUERY_PASSWORD, and pass --ignored.
use opents_core::{generate_identity, GroupKind, GroupPermission, ServerPropertyPatch, Session, Snapshot};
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
#[ignore = "uploads images and changes one group on a disposable loopback TS3 server"]
async fn avatar_and_group_icon_round_trip() {
    use base64::Engine as _;
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER").unwrap().parse().unwrap();
    let control: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && control.ip().is_loopback());
    let tcp = TcpStream::connect(control).unwrap();
    tcp.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut stream = BufReader::new(tcp);
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(!password.chars().any(|c| c.is_whitespace() || matches!(c, '\\' | '|')));
    query(&mut stream, &format!("login serveradmin {password}"));
    query(&mut stream, "use sid=1");
    let session = Session::new(voice.to_string(), "OpenTS-Artwork-QA".into(), generate_identity(), None);
    let connected = wait_for(&session, |s| s.current_channel.is_some()).await;
    let member = connected.rooms.iter().flat_map(|r| &r.member_details).find(|m| m.is_self).unwrap();
    let uid = member.uid.clone().unwrap();
    let db = member.database_id;
    query(&mut stream, &format!("servergroupaddclient sgid=6 cldbid={db}"));
    let generation = connected.audio_generation;
    wait_for(&session, |s| s.rooms.iter().flat_map(|r| &r.member_details).any(|m| {
        m.is_self && m.server_groups.iter().any(|g| g.id == 6)
    })).await;

    let path = std::env::temp_dir().join(format!("opents-artwork-fixture-{}", std::process::id()));
    std::fs::create_dir(&path).unwrap();
    struct Cleanup(std::path::PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
    }
    let _cleanup = Cleanup(path.clone());
    let png = base64::engine::general_purpose::STANDARD
        .decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO9hDXsAAAAASUVORK5CYII=").unwrap();
    let revision = "e3c49070bdcd9ed780c32f633dfb6076";
    // TeamSpeak may report the upper half of the icon ID space as signed integers.
    let icon_id = 3_602_956_989u32;
    let source = path.join("source.png").to_str().unwrap().to_owned();
    std::fs::write(&source, &png).unwrap();
    let artwork = session.channel_file_job_for_generation(0, String::new(), generation);
    assert_eq!(artwork.upload_avatar(source.clone()).await.error, None);
    assert_eq!(session.set_avatar_revision(revision.into(), generation).await, None);
    let avatar = path.join("avatar.png").to_str().unwrap().to_owned();
    assert_eq!(artwork.download_avatar(uid.clone(), avatar.clone()).await.error, None);
    assert_eq!(std::fs::read(avatar).unwrap(), png);
    assert_eq!(artwork.remove_avatar().await.error, None);
    assert_eq!(session.set_avatar_revision(String::new(), generation).await, None);
    let absent_avatar = artwork.download_avatar(uid, path.join("absent.png").to_str().unwrap().into()).await;
    assert!(absent_avatar.error.is_some());

    assert_eq!(artwork.upload_server_icon(icon_id, source).await.error, None);
    let icon = path.join("icon.png").to_str().unwrap().to_owned();
    assert_eq!(artwork.download_server_icon(icon_id, icon.clone()).await.error, None);
    assert_eq!(std::fs::read(icon).unwrap(), png);
    let catalog = session.permission_catalog(generation).await;
    let definition = catalog.definitions.into_iter().find(|p| p.name == "i_icon_id").unwrap();
    let icon_permission = GroupPermission { id: definition.id, name: Some(definition.name), value: icon_id as i32,
                                           negated: false, skip: false };
    let response = session.set_group_permission(GroupKind::Server, 6, icon_permission, generation).await;
    assert_eq!(response.error, None);
    let groups = session.list_groups(GroupKind::Server, generation).await;
    assert!(groups.groups.iter().any(|g| g.id == 6 && g.icon_id == icon_id));
    let assigned = query(&mut stream, "servergrouplist");
    assert!(
        assigned.contains(&format!("iconid={icon_id}"))
            || assigned.contains(&format!("iconid={}", icon_id as i32))
    );
    session.disconnect();
    println!("Avatar upload, advertised revision, download and removal passed; uploaded group icon and assignment read back");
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
        r"serveredit virtualserver_name=Property-QA virtualserver_welcomemessage=Before\sQA virtualserver_maxclients=32 virtualserver_download_quota=256 virtualserver_upload_quota=128",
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
    let quota = initial.file_quota.expect("transfer quota");
    assert_eq!(quota.download_limit_mib, Some(256));
    assert_eq!(quota.upload_limit_mib, Some(128));
    assert_eq!(quota.downloaded_this_month, 0);
    assert_eq!(quota.uploaded_this_month, 0);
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
