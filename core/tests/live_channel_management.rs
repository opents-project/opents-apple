// Run ignored cases explicitly against an authorized server.
use opents_core::{
    generate_identity, ChannelCapacity, ChannelChange, ChannelLifetime, JoinFailure, ManagedCodec,
    Session, Snapshot,
};
use std::{io::Read, time::Duration};

async fn wait_for(session: &Session, matches: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(45), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if matches(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("server state transition timed out")
}

#[tokio::test]
#[ignore = "publishes synthetic OpenTS metadata to two peers on OPENTS_TEST_SERVER"]
async fn peers_observe_each_others_app_version() {
    let address = std::env::var("OPENTS_TEST_SERVER").expect("specify authorized test server");
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis();
    let first_name = format!("OTS-meta-A-{nonce}");
    let second_name = format!("OTS-meta-B-{nonce}");
    let first_version = "0.1.0-qa.1";
    let second_version = "0.1.0-qa.2";
    let first = Session::new(
        address.clone(),
        first_name.clone(),
        generate_identity(),
        Some(first_version.into()),
    );
    let second = Session::new(
        address,
        second_name.clone(),
        generate_identity(),
        Some(second_version.into()),
    );
    let sees = |snapshot: &Snapshot, name: &str, version: &str| {
        snapshot.rooms.iter().any(|room| {
            room.member_details.iter().any(|member| {
                !member.is_self
                    && member.name == name
                    && member.opents_version.as_deref() == Some(version)
            })
        })
    };
    wait_for(&first, |s| sees(s, &second_name, second_version)).await;
    wait_for(&second, |s| sees(s, &first_name, first_version)).await;
    first.disconnect();
    second.disconnect();
}

async fn verify_description(session: &Session, channel: u64, expected: &str) {
    assert_eq!(
        session
            .change_channel(
                ChannelChange::ReadDescription { channel },
                session.snapshot().audio_generation,
            )
            .await,
        None
    );
    wait_for(session, |snapshot| {
        snapshot
            .rooms
            .iter()
            .any(|room| room.id == channel && room.description.as_deref() == Some(expected))
    })
    .await;
}

#[tokio::test]
#[ignore = "creates an isolated temporary channel on OPENTS_TEST_SERVER"]
async fn create_edit_and_verify_password() {
    let address = std::env::var("OPENTS_TEST_SERVER").expect("specify authorized test server");
    let owner = Session::new(
        address.clone(),
        "OpenTS Channel QA".into(),
        generate_identity(),
        None,
    );
    let peer = Session::new(address, "OpenTS Join QA".into(), generate_identity(), None);
    let original = wait_for(&owner, |s| s.current_channel.is_some()).await;
    wait_for(&peer, |s| s.current_channel.is_some()).await;
    let mut random = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .unwrap()
        .read_exact(&mut random)
        .unwrap();
    let name = format!(
        "OpenTS-QA-{:02x}{:02x}{:02x}{:02x}",
        random[0], random[1], random[2], random[3]
    );
    let password: String = random[4..]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let set_password_on_edit = std::env::var_os("OPENTS_SET_PASSWORD_ON_EDIT").is_some();
    let failure = owner
        .change_channel(
            ChannelChange::Create {
                parent: 0,
                name: name.clone(),
                lifetime: ChannelLifetime::Temporary,
                codec: None,
                topic: "初始主题".into(),
                description: "Initial description".into(),
                password: if set_password_on_edit {
                    String::new()
                } else {
                    password.clone()
                },
                capacity: None,
            },
            original.audio_generation,
        )
        .await;
    assert_eq!(failure, None, "create rejected");
    let snapshot = wait_for(&owner, |s| {
        s.rooms.iter().any(|r| {
            r.name == name
                && r.password_required != set_password_on_edit
                && Some(r.id) == s.current_channel
        })
    })
    .await;
    let id = snapshot.current_channel.unwrap();
    wait_for(&peer, |s| {
        s.rooms
            .iter()
            .any(|room| room.id == id && room.topic.as_deref() == Some("初始主题"))
    })
    .await;
    verify_description(&peer, id, "Initial description").await;
    let edited = format!("{name}-edited");
    let failure = owner
        .change_channel(
            ChannelChange::Edit {
                channel: id,
                name: Some(edited.clone()),
                lifetime: None,
                codec: Some(ManagedCodec::Music),
                topic: Some("第二个主题".into()),
                description: Some("喵喵\nSecond line".into()),
                password: set_password_on_edit.then(|| password.clone()),
                capacity: None,
            },
            snapshot.audio_generation,
        )
        .await;
    assert_eq!(failure, None, "edit rejected");
    wait_for(&peer, |s| {
        s.rooms.iter().any(|r| {
            r.id == id
                && r.name == edited
                && r.password_required
                && r.codec == "OpusMusic"
                && r.topic.as_deref() == Some("第二个主题")
        })
    })
    .await;
    verify_description(&peer, id, "喵喵\nSecond line").await;
    assert_eq!(
        owner
            .change_channel(
                ChannelChange::Edit {
                    channel: id,
                    name: None,
                    lifetime: None,
                    codec: None,
                    password: None,
                    topic: None,
                    description: Some(String::new()),
                    capacity: None,
                },
                owner.snapshot().audio_generation,
            )
            .await,
        None
    );
    verify_description(&peer, id, "").await;
    assert_eq!(
        peer.snapshot()
            .rooms
            .iter()
            .find(|room| room.id == id)
            .unwrap()
            .topic
            .as_deref(),
        Some("第二个主题")
    );
    let set_topic = |topic| ChannelChange::Edit {
        channel: id,
        name: None,
        lifetime: None,
        codec: None,
        password: None,
        topic: Some(topic),
        description: None,
        capacity: None,
    };
    let invalid = owner
        .change_channel(
            set_topic("话".repeat(86)),
            owner.snapshot().audio_generation,
        )
        .await;
    assert_eq!(
        invalid.as_deref(),
        Some("Enter a single-line topic of up to 255 UTF-8 bytes.")
    );
    assert_eq!(
        owner
            .change_channel(set_topic(String::new()), owner.snapshot().audio_generation)
            .await,
        None
    );
    wait_for(&peer, |s| {
        s.rooms
            .iter()
            .any(|room| room.id == id && room.topic.as_deref().unwrap_or_default().is_empty())
    })
    .await;
    assert!(peer.join_channel(id, "incorrect".into()).await.is_some());
    assert!(peer.join_channel(id, password).await.is_none());
    peer.disconnect();
    owner.disconnect();
    eprintln!("Created and edited temporary channel {id}; independent client verified codec, descriptions, password rejection and successful join.");
}

fn capacity_checkpoint(action: &str, channel: u64) {
    println!("CHECKPOINT {action} {channel}");
    let mut line = String::new();
    assert!(std::io::stdin().read_line(&mut line).unwrap() > 0);
}

async fn create_with_capacity(
    session: &Session,
    name: &str,
    capacity: Option<ChannelCapacity>,
) -> u64 {
    let change = ChannelChange::Create {
        parent: 0,
        name: name.into(),
        lifetime: ChannelLifetime::Temporary,
        codec: None,
        password: String::new(),
        topic: String::new(),
        description: String::new(),
        capacity,
    };
    assert_eq!(
        session
            .change_channel(change, session.snapshot().audio_generation)
            .await,
        None
    );
    wait_for(session, |snapshot| {
        snapshot
            .rooms
            .iter()
            .any(|room| room.name == name && Some(room.id) == snapshot.current_channel)
    })
    .await
    .current_channel
    .unwrap()
}

async fn change_capacity(
    session: &Session,
    channel: u64,
    name: Option<String>,
    capacity: Option<ChannelCapacity>,
) -> Option<String> {
    let change = ChannelChange::Edit {
        channel,
        name,
        lifetime: None,
        codec: None,
        password: None,
        topic: None,
        description: None,
        capacity,
    };
    session
        .change_channel(change, session.snapshot().audio_generation)
        .await
}

async fn verify_capacity(session: &Session, channel: u64, capacity: ChannelCapacity) {
    wait_for(session, |snapshot| {
        snapshot
            .rooms
            .iter()
            .any(|room| room.id == channel && room.capacity == Some(capacity))
    })
    .await;
}

#[tokio::test]
#[ignore = "requires a disposable TS3 instance and a ServerQuery driver"]
async fn channel_capacity_and_permissions() {
    const CHANNEL_MAXCLIENTS_REACHED: u32 = 0x0309;
    let address = std::env::var("OPENTS_TEST_SERVER").expect("specify authorized test server");
    let owner = Session::new(
        address.clone(),
        "OpenTS-Capacity-Owner".into(),
        generate_identity(),
        None,
    );
    let peer = Session::new(
        address.clone(),
        "OpenTS-Capacity-Peer".into(),
        generate_identity(),
        None,
    );
    let lobby = wait_for(&owner, |snapshot| snapshot.current_channel.is_some())
        .await
        .current_channel
        .unwrap();
    wait_for(&peer, |snapshot| snapshot.current_channel.is_some()).await;
    capacity_checkpoint("grant", 0);

    let default_channel = create_with_capacity(&owner, "OpenTS-Capacity-Default", None).await;
    capacity_checkpoint("default", default_channel);
    let unlimited = ChannelCapacity::Unlimited;
    let explicit = create_with_capacity(&owner, "OpenTS-Capacity-Unlimited", Some(unlimited)).await;
    verify_capacity(&peer, explicit, unlimited).await;
    capacity_checkpoint("explicit-unlimited", explicit);

    let one = ChannelCapacity::Limited { maximum: 1 };
    let limited = create_with_capacity(&owner, "OpenTS-Capacity-Limited", Some(one)).await;
    verify_capacity(&peer, limited, one).await;
    capacity_checkpoint("finite-create", limited);
    assert!(matches!(
        peer.join_channel(limited, String::new()).await,
        Some(JoinFailure::ServerRejected {
            code: CHANNEL_MAXCLIENTS_REACHED,
            ..
        })
    ));
    let denied = change_capacity(&peer, limited, None, Some(unlimited))
        .await
        .expect("guest edit accepted");
    assert!(denied.to_lowercase().contains("permission"), "{denied}");
    println!("Guest capacity edit rejected: {denied}");
    capacity_checkpoint("guest-edit-denied", limited);

    let renamed = "OpenTS-Capacity-Renamed";
    assert_eq!(
        change_capacity(&owner, limited, Some(renamed.into()), None).await,
        None
    );
    wait_for(&peer, |snapshot| {
        snapshot
            .rooms
            .iter()
            .any(|room| room.id == limited && room.name == renamed && room.capacity == Some(one))
    })
    .await;
    capacity_checkpoint("renamed", limited);

    // TS3 rejects a zero limit on a temporary channel through the voice protocol.
    let promote = ChannelChange::Edit {
        channel: limited,
        name: None,
        lifetime: Some(ChannelLifetime::Permanent),
        codec: None,
        password: None,
        topic: None,
        description: None,
        capacity: None,
    };
    assert_eq!(
        owner
            .change_channel(promote, owner.snapshot().audio_generation)
            .await,
        None
    );
    assert!(owner.join_channel(lobby, String::new()).await.is_none());
    for (label, capacity) in [
        ("zero", ChannelCapacity::Limited { maximum: 0 }),
        (
            "maximum",
            ChannelCapacity::Limited {
                maximum: i32::MAX as u32,
            },
        ),
        ("edit-unlimited", unlimited),
    ] {
        assert_eq!(
            change_capacity(&owner, limited, None, Some(capacity)).await,
            None
        );
        verify_capacity(&peer, limited, capacity).await;
        capacity_checkpoint(label, limited);
    }

    // The Query driver edits only the numeric wire field and the name. Wait for the name
    // so the assertion is checking the new notification with the old unlimited flag.
    capacity_checkpoint("numeric-only", limited);
    wait_for(&peer, |snapshot| {
        snapshot.rooms.iter().any(|room| {
            room.id == limited
                && room.name == "OpenTS-Capacity-Numeric-Only"
                && room.capacity == Some(unlimited)
        })
    })
    .await;

    let two = ChannelCapacity::Limited { maximum: 2 };
    assert_eq!(
        change_capacity(&owner, limited, None, Some(two)).await,
        None
    );
    verify_capacity(&peer, limited, two).await;
    capacity_checkpoint("edit-finite", limited);

    let new_client = Session::new(
        address,
        "OpenTS-Capacity-Reopen".into(),
        generate_identity(),
        None,
    );
    verify_capacity(&new_client, limited, two).await;
    assert!(owner.join_channel(limited, String::new()).await.is_none());
    assert!(peer.join_channel(limited, String::new()).await.is_none());
    assert!(matches!(
        new_client.join_channel(limited, String::new()).await,
        Some(JoinFailure::ServerRejected {
            code: CHANNEL_MAXCLIENTS_REACHED,
            ..
        })
    ));
    new_client.disconnect();
    peer.disconnect();
    owner.disconnect();
}
