// Run only against a disposable loopback TS3 instance with an empty ban list.
// Supply OPENTS_TEST_SERVER, OPENTS_TEST_QUERY and OPENTS_TEST_QUERY_PASSWORD,
// then run cargo test --test live_moderation -- --ignored --nocapture --test-threads=1.
use opents_core::{generate_identity, MemberModeration, RoomMember, Session, Snapshot};
use std::io::{BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

fn query(stream: &mut BufReader<TcpStream>, command: &str) -> String {
    std::thread::sleep(Duration::from_millis(1050)); // Pace fixture commands for ServerQuery flood limits.
    writeln!(stream.get_mut(), "{command}").unwrap();
    let mut response = String::new();
    loop {
        let mut line = String::new();
        assert_ne!(stream.read_line(&mut line).unwrap(), 0);
        response.push_str(line.trim());
        response.push('\n');
        if line.trim_start().starts_with("error id=") {
            return response;
        }
    }
}

async fn wait_for(session: &Session, check: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(25), async {
        loop {
            let snapshot = session.snapshot();
            if check(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .unwrap_or_else(|_| {
        let snapshot = session.snapshot();
        panic!(
            "TS3 state timed out: server={:?}, reconnecting={}, error={:?}, channel={:?}",
            snapshot.server, snapshot.reconnecting, snapshot.error, snapshot.current_channel
        );
    })
}

fn member(snapshot: &Snapshot, name: &str) -> Option<(u64, RoomMember)> {
    snapshot.rooms.iter().find_map(|room| {
        room.member_details
            .iter()
            .find(|member| member.name == name)
            .map(|member| (room.id, member.clone()))
    })
}

async fn moderate(
    session: &Session,
    target: &(u64, RoomMember),
    op: MemberModeration,
) -> Option<String> {
    session
        .moderate_member(
            op,
            target.1.client_id,
            target.1.database_id,
            target.0,
            session.snapshot().audio_generation,
        )
        .await
}

#[tokio::test]
#[ignore = "records a synthetic complaint on a disposable loopback TS3 instance"]
async fn complaint_round_trip() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let control: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && control.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));
    let stream = TcpStream::connect(control).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut stream = BufReader::new(stream);
    assert!(query(&mut stream, &format!("login serveradmin {password}")).contains("error id=0 "));
    assert!(query(&mut stream, "use sid=1").contains("error id=0 "));

    let connect =
        |name: &str| Session::new(voice.to_string(), name.into(), generate_identity(), None);
    let sender = connect("ComplaintQASender");
    let target = connect("ComplaintQATarget");
    let snapshot = wait_for(&sender, |s| {
        ["ComplaintQASender", "ComplaintQATarget"]
            .iter()
            .all(|name| member(s, name).is_some_and(|entry| entry.1.database_id != 0))
    })
    .await;
    let sender_member = member(&snapshot, "ComplaintQASender").unwrap().1;
    let target_member = member(&snapshot, "ComplaintQATarget").unwrap().1;
    let generation = snapshot.audio_generation;
    let complain = |client: &RoomMember, generation| {
        let (id, db_id) = (client.client_id, client.database_id);
        sender.complain_about_member(id, db_id, "QA | 记录".into(), generation)
    };

    assert_eq!(
        complain(&target_member, generation + 1).await.as_deref(),
        Some("Connection interrupted")
    );
    assert_eq!(
        complain(&sender_member, generation).await.as_deref(),
        Some("Invalid moderation target")
    );
    for (db_id, permission, value) in [
        (
            target_member.database_id,
            "i_client_needed_complain_power",
            50,
        ),
        (sender_member.database_id, "i_client_complain_power", 0),
    ] {
        let result = query(
            &mut stream,
            &format!(
                "clientaddperm cldbid={db_id} permsid={permission} permvalue={value} permskip=0"
            ),
        );
        assert!(result.contains("error id=0 "), "{result}");
    }
    let denied = complain(&target_member, generation)
        .await
        .unwrap_or_default();
    assert!(denied.contains("Server denied permission"), "{denied}");
    let lookup = format!("complainlist tcldbid={}", target_member.database_id);
    assert!(!query(&mut stream, &lookup).contains("ComplaintQASender"));

    let allow = format!(
        "clientaddperm cldbid={} permsid=i_client_complain_power permvalue=60 permskip=0",
        sender_member.database_id
    );
    assert!(query(&mut stream, &allow).contains("error id=0 "));
    assert_eq!(complain(&target_member, generation).await, None);
    let recorded = query(&mut stream, &lookup);
    assert!(
        recorded.contains(&format!("fcldbid={} ", sender_member.database_id)),
        "{recorded}"
    );
    assert!(recorded.contains(r"message=QA\s\p\s记录"), "{recorded}");

    let denied_list = sender.list_server_complaints(generation).await;
    assert!(denied_list.complaints.is_empty());
    assert!(denied_list
        .error
        .as_deref()
        .is_some_and(|e| e.contains("Server denied permission")));

    let target_generation = target.snapshot().audio_generation;
    let reporter_id = sender_member.database_id;
    let target_id = target_member.database_id;
    for (id, name, value) in [
        (target_id, "b_client_complain_list", 1),
        (target_id, "i_client_complain_power", 75),
    ] {
        let grant =
            format!("clientaddperm cldbid={id} permsid={name} permvalue={value} permskip=0");
        assert!(query(&mut stream, &grant).contains("error id=0 "));
    }
    assert_eq!(
        target
            .complain_about_member(
                sender_member.client_id,
                reporter_id,
                "Second QA record".into(),
                target_generation,
            )
            .await,
        None
    );

    let listed = target.list_server_complaints(target_generation).await;
    assert_eq!(listed.error, None);
    let ours = listed
        .complaints
        .iter()
        .find(|row| row.target_database_id == target_id && row.reporter_database_id == reporter_id)
        .expect("complaint from the first test member");
    assert_eq!(ours.target_name, "ComplaintQATarget");
    assert_eq!(ours.reporter_name, "ComplaintQASender");
    assert_eq!(ours.reason, "QA | 记录");
    assert!(ours.submitted_at > 0);
    assert!(listed
        .complaints
        .iter()
        .any(|row| row.target_database_id == reporter_id
            && row.reporter_database_id == target_id
            && row.reason == "Second QA record"));
    assert_eq!(
        target
            .remove_server_complaint(target_id, reporter_id, target_generation + 1)
            .await
            .as_deref(),
        Some("Connection interrupted"),
    );
    assert!(target
        .remove_server_complaint(target_id, reporter_id, target_generation)
        .await
        .as_deref()
        .is_some_and(|e| e.contains("Server denied permission")));
    assert!(query(&mut stream, &lookup).contains(r"message=QA\s\p\s记录"));

    let grant_delete = format!(
        "clientaddperm cldbid={target_id} permsid=b_client_complain_delete permvalue=1 permskip=0"
    );
    assert!(query(&mut stream, &grant_delete).contains("error id=0 "));
    assert_eq!(
        target
            .remove_server_complaint(target_id, reporter_id, target_generation)
            .await,
        None
    );
    assert!(!query(&mut stream, &lookup).contains("ComplaintQASender"));
    let refreshed = target.list_server_complaints(target_generation).await;
    assert_eq!(refreshed.error, None);
    assert!(!refreshed
        .complaints
        .iter()
        .any(|row| row.target_database_id == target_id && row.reporter_database_id == reporter_id));
    assert!(refreshed
        .complaints
        .iter()
        .any(|row| row.target_database_id == reporter_id && row.reporter_database_id == target_id));
    assert_eq!(
        target
            .remove_server_complaint(reporter_id, target_id, target_generation)
            .await,
        None
    );
    let empty = target.list_server_complaints(target_generation).await;
    assert_eq!(empty.error, None);
    assert!(empty.complaints.is_empty());

    sender.disconnect();
    target.disconnect();
}

#[tokio::test]
#[ignore = "kicks clients and changes ban rules on a disposable loopback TS3 instance"]
async fn moderation_round_trip() {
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
    let login = query(&mut stream, &format!("login serveradmin {password}"));
    assert!(login.contains("error id=0 "));
    assert!(query(&mut stream, "use sid=1").contains("error id=0 "));
    // The disposable fixture runs several clients behind one loopback forwarder.
    // Keep the independent anti-flood IP block from affecting moderation assertions.
    let settings = query(
        &mut stream,
        "serveredit virtualserver_antiflood_points_needed_ip_block=10000",
    );
    assert!(settings.contains("error id=0 "), "{settings}");
    let response = query(&mut stream, "servergrouplist");
    let admin_group = response
        .split('|')
        .find(|row| row.contains("name=Server\\sAdmin type=1 "))
        .and_then(|row| {
            row.split_whitespace()
                .find_map(|token| token.strip_prefix("sgid="))
        })
        .unwrap();
    let response = query(
        &mut stream,
        "channelcreate channel_name=Moderation-QA channel_flag_permanent=1",
    );
    assert!(response.contains("error id=0 "), "{response}");
    let channel = response
        .split_whitespace()
        .find_map(|part| part.strip_prefix("cid="))
        .unwrap()
        .parse::<u64>()
        .unwrap();
    let connect =
        |name: &str, identity: String| Session::new(voice.to_string(), name.into(), identity, None);
    let admin = connect("ModQA Admin", generate_identity());
    let guest_identity = generate_identity();
    let guest = connect("ModQA Guest", guest_identity.clone());
    let admin_ready = wait_for(&admin, |s| {
        member(s, "ModQA Admin").is_some_and(|m| m.1.database_id != 0)
    })
    .await;
    let admin_target = member(&admin_ready, "ModQA Admin").unwrap();
    let default_channel = admin_target.0;
    let grant = query(
        &mut stream,
        &format!(
            "servergroupaddclient sgid={admin_group} cldbid={}",
            admin_target.1.database_id
        ),
    );
    assert!(grant.contains("error id=0 "), "{grant}");
    wait_for(&guest, |s| member(s, "ModQA Guest").is_some()).await;
    assert!(guest.join_channel(channel, String::new()).await.is_none());
    let snapshot = wait_for(&admin, |s| {
        member(s, "ModQA Guest").is_some_and(|m| m.0 == channel)
    })
    .await;
    let guest_target = member(&snapshot, "ModQA Guest").unwrap();
    let guest_admin_target = wait_for(&guest, |s| member(s, "ModQA Admin").is_some()).await;
    let guest_admin_target = member(&guest_admin_target, "ModQA Admin").unwrap();
    for op in [
        MemberModeration::KickChannel,
        MemberModeration::KickServer,
        MemberModeration::BanOneHour,
    ] {
        let error = moderate(&guest, &guest_admin_target, op)
            .await
            .expect("guest action was accepted");
        assert!(error.to_lowercase().contains("permission"), "{error}");
        eprintln!("Guest moderation rejected: {error}");
    }
    let rejected_list = guest
        .list_server_bans(guest.snapshot().audio_generation)
        .await;
    let denied = rejected_list.error.expect("guest ban list was accepted");
    assert!(denied.to_lowercase().contains("permission"), "{denied}");
    let generation = admin.snapshot().audio_generation;
    let empty = admin.list_server_bans(generation).await;
    assert_eq!(empty.error, None);
    assert!(empty.bans.is_empty());
    let seeded = query(&mut stream, "banadd name=ModQA-Offliner time=60");
    assert!(seeded.contains("error id=0 "), "{seeded}");
    let existing = admin.list_server_bans(generation).await;
    assert_eq!(existing.error, None);
    let rule = existing
        .bans
        .iter()
        .find(|rule| rule.name == "ModQA-Offliner")
        .unwrap();
    let error = guest
        .remove_server_ban(rule.id, guest.snapshot().audio_generation)
        .await
        .expect("guest unban was accepted");
    assert!(error.to_lowercase().contains("permission"), "{error}");
    let still_listed = admin.list_server_bans(generation).await;
    assert!(still_listed.bans.iter().any(|item| item.id == rule.id));
    assert_eq!(admin.remove_server_ban(rule.id, generation).await, None);
    eprintln!("Guest unban rejected; admin could remove a preexisting name rule");
    assert_eq!(
        moderate(&admin, &guest_target, MemberModeration::KickChannel).await,
        None
    );
    wait_for(&admin, |s| {
        member(s, "ModQA Guest").is_some_and(|m| m.0 == default_channel)
    })
    .await;
    let info = query(
        &mut stream,
        &format!("clientinfo clid={}", guest_target.1.client_id),
    );
    assert!(info
        .split_whitespace()
        .any(|part| part == format!("cid={default_channel}")));
    eprintln!("Channel kick moved guest to default channel");
    assert_eq!(
        moderate(&admin, &guest_target, MemberModeration::KickChannel)
            .await
            .as_deref(),
        Some("Member changed channels")
    );
    assert_eq!(
        moderate(&admin, &guest_target, MemberModeration::KickServer).await,
        None
    );
    wait_for(&admin, |s| member(s, "ModQA Guest").is_none()).await;
    let info = query(
        &mut stream,
        &format!("clientinfo clid={}", guest_target.1.client_id),
    );
    assert!(info.contains("invalid\\sclientID"), "{info}");
    let guest = connect("ModQA Guest", guest_identity.clone());
    let snapshot = wait_for(&admin, |s| member(s, "ModQA Guest").is_some()).await;
    eprintln!("Server kick disconnected guest, who could reconnect");
    let guest_target = member(&snapshot, "ModQA Guest").unwrap();
    assert_eq!(
        moderate(&admin, &guest_target, MemberModeration::BanOneHour).await,
        None
    );
    wait_for(&admin, |s| member(s, "ModQA Guest").is_none()).await;
    let query_list = query(&mut stream, "banlist");
    let response = admin.list_server_bans(generation).await;
    assert_eq!(response.error, None, "ServerQuery ban data: {query_list}");
    assert!(
        !response.bans.is_empty(),
        "OpenTS ban list did not show the new rules"
    );
    for ban in &response.bans {
        assert!(query_list.contains(&format!("banid={} ", ban.id)));
    }
    let banned = connect("ModQA Guest", guest_identity.clone());
    let rejected = wait_for(&banned, |s| s.error.is_some()).await;
    assert!(rejected.error.unwrap().to_lowercase().contains("ban"));
    eprintln!("Ban disconnected guest and rejected a fresh connection");
    for ban in response.bans {
        assert_eq!(admin.remove_server_ban(ban.id, generation).await, None);
    }
    let empty = admin.list_server_bans(generation).await;
    assert_eq!(empty.error, None);
    assert!(empty.bans.is_empty());
    let cleared = query(&mut stream, "banlist");
    assert!(
        cleared.contains("error id=1281 ") || cleared.contains("error id=0 "),
        "{cleared}"
    );
    assert!(!cleared.contains("banid="), "{cleared}");
    eprintln!("Admin and ServerQuery both show an empty ban list");
    guest.disconnect();
    banned.disconnect();
    tokio::time::sleep(Duration::from_secs(3)).await;
    let restored = connect("ModQA Restored", guest_identity);
    let result = wait_for(&restored, |s| {
        member(s, "ModQA Restored").is_some() || s.error.is_some()
    })
    .await;
    assert_eq!(result.error, None);
    eprintln!("Unban cleared rules and restored connectivity");
    guest.disconnect();
    restored.disconnect();
    admin.disconnect();
}
