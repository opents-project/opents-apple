// Run against a disposable loopback TS3 server with OPENTS_TEST_SERVER, OPENTS_TEST_QUERY,
// and OPENTS_TEST_QUERY_PASSWORD set: cargo test --test live_talk_power -- --ignored --nocapture.
use opents_core::{
    generate_identity, RoomMember, Session, Snapshot, TalkPowerChange, TalkPowerFailure,
    WhisperTargets,
};
use std::{net::SocketAddr, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpStream,
};

async fn query(connection: &mut BufReader<TcpStream>, command: &str) -> String {
    tokio::time::sleep(Duration::from_millis(1100)).await;
    let stream = connection.get_mut();
    stream.write_all(command.as_bytes()).await.unwrap();
    stream.write_all(b"\n").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut output = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(connection.read_line(&mut line).await.unwrap(), 0);
            let line = line.trim();
            if line.starts_with("error id=") {
                assert!(line.starts_with("error id=0 "), "{line}");
                return output;
            }
            output.push_str(line);
        }
    })
    .await
    .expect("TS3 Query command timed out")
}

async fn wait_for(session: &Session, ready: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if ready(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("talk power state did not arrive")
}

fn member<'a>(snapshot: &'a Snapshot, uid: &str) -> Option<&'a RoomMember> {
    snapshot
        .rooms
        .iter()
        .flat_map(|room| &room.member_details)
        .find(|member| member.uid.as_deref() == Some(uid))
}

fn id(response: &str, key: &str) -> u64 {
    response
        .split_whitespace()
        .find_map(|field| field.strip_prefix(key))
        .unwrap()
        .parse()
        .unwrap()
}

async fn sent_frames(session: &Session) -> u64 {
    send_pcm(session, None).await
}

async fn wait_for_audio(receiver: &Session, previous: u64, context: &str) {
    tokio::time::timeout(Duration::from_secs(2), async {
        while receiver.audio().diagnostics().rx_packets <= previous {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect(context);
}

#[tokio::test]
#[ignore = "requires a disposable loopback TS3 server"]
async fn away_preserves_listening_and_whisper_uses_a_confirmed_temporary_return() {
    let address: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    assert!(address.ip().is_loopback());
    let connect =
        |name: &str| Session::new(address.to_string(), name.into(), generate_identity(), None);
    let background = connect("Background QA");
    let target = connect("Target QA");
    let witness = connect("Witness QA");
    for session in [&background, &target, &witness] {
        session.audio().set_devices(true, true, false, false);
        wait_for(session, |s| {
            member(s, &s.identity_uid).is_some_and(|m| m.microphone_enabled && m.output_enabled)
        })
        .await;
    }
    let uid = background.snapshot().identity_uid;
    let generation = background.snapshot().audio_generation;
    let target_uid = target.snapshot().identity_uid;
    wait_for(&background, |s| member(s, &target_uid).is_some()).await;

    for reason in ["", "稍后回来"] {
        // Space state changes so the test exercises routing independently of TS3 flood limits.
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(
            background
                .set_away(Some(reason.to_owned()), generation)
                .await,
            None
        );
        wait_for(&target, |s| {
            member(s, &uid).is_some_and(|m| m.away_message.as_deref() == Some(reason))
        })
        .await;

        let heard_before = background.audio().diagnostics().rx_packets;
        assert!(sent_frames(&witness).await > 0);
        wait_for_audio(
            &background,
            heard_before,
            "away listener missed ordinary channel audio",
        )
        .await;
        tokio::time::sleep(Duration::from_secs(2)).await;

        let bystander_before = witness.audio().diagnostics().rx_packets;
        assert_eq!(sent_frames(&background).await, 0);
        let audio = background.audio();
        audio.set_channel_capture_suppressed(true);
        assert_eq!(background.set_away(None, generation).await, None);
        wait_for(&target, |s| {
            member(s, &uid).is_some_and(|m| m.away_message.is_none())
        })
        .await;
        let token = audio.begin_group_whisper(WhisperTargets {
            channels: vec![],
            client_uids: vec![target_uid.clone()],
        });
        let target_before = target.audio().diagnostics().rx_packets;
        assert!(send_pcm(&background, Some((token, 1))).await > 0);
        wait_for_audio(
            &target,
            target_before,
            "whisper after the confirmed temporary return did not reach the target",
        )
        .await;
        assert!(audio.group_whisper_has_sent(token));
        audio.end_group_whisper(token);
        audio.submit_capture(vec![0.15; 960]);
        tokio::time::sleep(Duration::from_secs(2)).await;
        assert_eq!(witness.audio().diagnostics().rx_packets, bystander_before);

        assert_eq!(
            background
                .set_away(Some(reason.to_owned()), generation)
                .await,
            None
        );
        wait_for(&target, |s| {
            member(s, &uid).is_some_and(|m| m.away_message.as_deref() == Some(reason))
        })
        .await;
        audio.set_channel_capture_suppressed(false);
        assert_eq!(sent_frames(&background).await, 0);
    }
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(background.set_away(None, generation).await, None);
    let before = witness.audio().diagnostics().rx_packets;
    assert!(sent_frames(&background).await > 0);
    wait_for_audio(
        &witness,
        before,
        "ordinary audio did not resume after clearing away",
    )
    .await;
    for session in [&background, &target, &witness] {
        session.disconnect();
    }
}

async fn send_pcm(session: &Session, group: Option<(u64, u64)>) -> u64 {
    let voice = session.audio();
    let before = voice.diagnostics();
    for _ in 0..4 {
        let samples = vec![0.15; 960];
        if let Some((token, segment)) = group {
            voice.submit_group_pcm(token, segment, samples);
        } else {
            voice.submit_capture(samples);
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    let after = voice.diagnostics();
    assert!(after.tx_enqueued > before.tx_enqueued);
    after.tx_sent - before.tx_sent
}

#[tokio::test]
#[ignore = "creates a moderated channel and grants one identity rights on a disposable TS3 instance"]
async fn request_cancel_grant_and_revoke_talk_power() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let query_address: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && query_address.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));

    let mut control = BufReader::new(TcpStream::connect(query_address).await.unwrap());
    query(&mut control, &format!("login serveradmin {password}")).await;
    query(&mut control, "use sid=1").await;
    let rooms = query(&mut control, "channelcreate channel_name=Talk\\sPower\\sQA channel_flag_permanent=1 channel_needed_talk_power=50").await;
    let channel = id(&rooms, "cid=");
    let groups = query(&mut control, "servergrouplist").await;
    let admin_group = groups
        .split('|')
        .find(|row| row.contains("name=Server\\sAdmin type=1"))
        .map(|row| id(row, "sgid="))
        .expect("default Server Admin group");
    let connect =
        |name: &str| Session::new(voice.to_string(), name.into(), generate_identity(), None);
    let requester = connect("TalkQARequester");
    let moderator = connect("TalkQAModerator");
    let visitor = connect("TalkQAVisitor");
    let moderator_initial = wait_for(&moderator, |s| member(s, &s.identity_uid).is_some()).await;
    let moderator_id = member(&moderator_initial, &moderator_initial.identity_uid)
        .unwrap()
        .database_id;
    query(
        &mut control,
        &format!("servergroupaddclient sgid={admin_group} cldbid={moderator_id}"),
    )
    .await;

    let first = wait_for(&requester, |s| member(s, &s.identity_uid).is_some()).await;
    let lobby = first.current_channel.unwrap();
    let requester_uid = first.identity_uid;
    assert_ne!(channel, lobby);
    for session in [&requester, &moderator, &visitor] {
        wait_for(session, |s| s.rooms.iter().any(|room| room.id == channel)).await;
        assert!(session.join_channel(channel, String::new()).await.is_none());
        wait_for(session, |s| s.current_channel == Some(channel)).await;
    }
    let initial = wait_for(&moderator, |s| member(s, &requester_uid).is_some()).await;
    let target = member(&initial, &requester_uid).unwrap();
    assert_eq!(
        initial
            .rooms
            .iter()
            .find(|r| r.id == channel)
            .unwrap()
            .needed_talk_power,
        Some(50)
    );
    assert!(target.talk_power < 50 && !target.talk_power_granted);
    let base_talk_power = target.talk_power;
    let target_id = target.client_id;
    let target_database = target.database_id;
    let generation = first.audio_generation;
    let request = |reason: Option<&str>| TalkPowerChange::Request {
        reason: reason.map(str::to_owned),
    };
    let set_grant = |granted, uid: &str| TalkPowerChange::Member {
        client_id: target_id,
        database_id: target_database,
        uid: uid.into(),
        granted,
    };

    assert_eq!(
        requester
            .change_talk_power(request(Some("stale")), channel, generation + 1)
            .await,
        Some(TalkPowerFailure::Interrupted)
    );
    assert_eq!(
        requester
            .change_talk_power(request(Some("other channel")), lobby, generation)
            .await,
        Some(TalkPowerFailure::ChannelChanged)
    );
    for reason in ["", "申请发言 | QA"] {
        assert_eq!(
            requester
                .change_talk_power(request(Some(reason)), channel, generation)
                .await,
            None
        );
        wait_for(&moderator, |s| {
            member(s, &requester_uid)
                .unwrap()
                .talk_power_request
                .as_deref()
                == Some(reason)
        })
        .await;
        let row = query(&mut control, &format!("clientinfo clid={target_id}")).await;
        assert!(id(&row, "client_talk_request=") > 0);
        assert_eq!(
            requester
                .change_talk_power(request(None), channel, generation)
                .await,
            None
        );
        wait_for(&moderator, |s| {
            member(s, &requester_uid)
                .unwrap()
                .talk_power_request
                .is_none()
        })
        .await;
        let row = query(&mut control, &format!("clientinfo clid={target_id}")).await;
        assert!(row.contains("client_talk_request=0"));
    }
    println!("OpenTS and ServerQuery confirm request/cancel with and without a reason");

    let guest_generation = visitor.snapshot().audio_generation;
    let denied = visitor
        .change_talk_power(set_grant(true, &requester_uid), channel, guest_generation)
        .await;
    assert!(
        matches!(denied, Some(TalkPowerFailure::PermissionDenied { .. })),
        "{denied:?}"
    );
    let moderator_generation = moderator.snapshot().audio_generation;
    assert_eq!(
        moderator
            .change_talk_power(
                set_grant(true, "nonmatching UID"),
                channel,
                moderator_generation
            )
            .await,
        Some(TalkPowerFailure::MemberUnavailable)
    );
    assert_eq!(
        requester
            .change_talk_power(request(Some("Please grant")), channel, generation)
            .await,
        None
    );
    requester.audio().set_devices(true, true, false, false);
    wait_for(&requester, |s| {
        member(s, &requester_uid).is_some_and(|me| me.microphone_enabled && me.output_enabled)
    })
    .await;
    assert_eq!(sent_frames(&requester).await, 0);
    for grant in [true, false] {
        assert_eq!(
            moderator
                .change_talk_power(
                    set_grant(grant, &requester_uid),
                    channel,
                    moderator_generation
                )
                .await,
            None
        );
        let row = query(&mut control, &format!("clientinfo clid={target_id}")).await;
        assert!(row.contains(&format!("client_is_talker={}", u8::from(grant))));
        if grant {
            assert!(
                row.contains("client_talk_request=0"),
                "TS3 should clear the accepted request"
            );
        }
        println!("ServerQuery confirmed talker flag {grant}");
        let observed = wait_for(&requester, |s| {
            member(s, &requester_uid).unwrap().talk_power_granted == grant
        })
        .await;
        let observed = member(&observed, &requester_uid).unwrap();
        assert_eq!(observed.talk_power, base_talk_power);
        assert!(observed.talk_power_request.is_none());
        assert_eq!(sent_frames(&requester).await > 0, grant);
    }
    assert!(requester.join_channel(lobby, String::new()).await.is_none());
    let row = query(&mut control, &format!("clientinfo clid={target_id}")).await;
    assert_eq!(id(&row, "cid="), lobby);
    wait_for(&moderator, |s| {
        !s.rooms
            .iter()
            .find(|room| room.id == channel)
            .unwrap()
            .member_details
            .iter()
            .any(|member| member.uid.as_deref() == Some(requester_uid.as_str()))
    })
    .await;
    assert_eq!(
        moderator
            .change_talk_power(
                set_grant(true, &requester_uid),
                channel,
                moderator_generation
            )
            .await,
        Some(TalkPowerFailure::MemberUnavailable)
    );
    println!("Guest grant rejected; moderator grant cleared request and allowed sending; revoke restored normal talk power; wrong UID and moved member rejected");
    for session in [&requester, &moderator, &visitor] {
        session.disconnect();
    }
}

#[tokio::test]
#[ignore = "uses a disposable TS3 server to verify routing, priority and recording notices"]
async fn whisper_priority_and_recording_interoperate() {
    let voice: SocketAddr = std::env::var("OPENTS_TEST_SERVER")
        .unwrap()
        .parse()
        .unwrap();
    let query_address: SocketAddr = std::env::var("OPENTS_TEST_QUERY").unwrap().parse().unwrap();
    assert!(voice.ip().is_loopback() && query_address.ip().is_loopback());
    let password = std::env::var("OPENTS_TEST_QUERY_PASSWORD").unwrap();
    assert!(password.bytes().all(|byte| byte.is_ascii_alphanumeric()));
    let mut control = BufReader::new(TcpStream::connect(query_address).await.unwrap());
    query(&mut control, &format!("login serveradmin {password}")).await;
    query(&mut control, "use sid=1").await;
    let group = query(&mut control, "servergrouplist")
        .await
        .split('|')
        .find(|entry| entry.contains("name=Server\\sAdmin type=1"))
        .map(|entry| id(entry, "sgid="))
        .expect("Server Admin group");
    let rooms = query(
        &mut control,
        "channelcreate channel_name=WhisperQA channel_flag_permanent=1",
    )
    .await;
    let remote_room = id(&rooms, "cid=");
    let connect =
        |name: &str| Session::new(voice.to_string(), name.into(), generate_identity(), None);
    let speaker = connect("WhisperQASpeaker");
    let recipient = connect("WhisperQARecipient");
    let witness = connect("WhisperQAWitness");
    let speaker_initial = wait_for(&speaker, |s| member(s, &s.identity_uid).is_some()).await;
    let witness_initial = wait_for(&witness, |s| member(s, &s.identity_uid).is_some()).await;
    let recipient_initial = wait_for(&recipient, |s| member(s, &s.identity_uid).is_some()).await;
    let lobby = speaker_initial.current_channel.unwrap();
    assert_ne!(lobby, remote_room);
    let speaker_db = member(&speaker_initial, &speaker_initial.identity_uid)
        .unwrap()
        .database_id;
    query(
        &mut control,
        &format!("servergroupaddclient sgid={group} cldbid={speaker_db}"),
    )
    .await;

    let target = member(&witness_initial, &witness_initial.identity_uid).unwrap();
    assert!(
        speaker
            .can_change_priority_speaker(
                target.client_id,
                target.database_id,
                lobby,
                speaker_initial.audio_generation,
            )
            .await,
        "the default Server Admin can change a guest's priority speaker status in a channel without direct permissions"
    );
    assert!(
        !recipient
            .can_change_priority_speaker(
                target.client_id,
                target.database_id,
                lobby,
                recipient_initial.audio_generation,
            )
            .await,
        "a guest does not qualify for the priority speaker action"
    );
    let change = |enabled: bool| TalkPowerChange::PrioritySpeaker {
        client_id: target.client_id,
        database_id: target.database_id,
        uid: witness_initial.identity_uid.clone(),
        enabled,
    };
    let denied = recipient
        .change_talk_power(change(true), lobby, recipient_initial.audio_generation)
        .await;
    assert!(
        matches!(denied, Some(TalkPowerFailure::PermissionDenied { .. })),
        "{denied:?}"
    );
    for enabled in [true, false] {
        let result = speaker
            .change_talk_power(change(enabled), lobby, speaker_initial.audio_generation)
            .await;
        assert_eq!(result, None);
        wait_for(&witness, |s| {
            member(s, &witness_initial.identity_uid)
                .unwrap()
                .priority_speaker
                == enabled
        })
        .await;
        let info = query(
            &mut control,
            &format!("clientinfo clid={}", target.client_id),
        )
        .await;
        assert_eq!(id(&info, "client_is_priority_speaker="), u64::from(enabled));
    }
    println!("Priority speaker toggle acknowledged and independently read back; guest rejected");

    let permission_catalog = query(&mut control, "permissionlist").await;
    if permission_catalog.contains("permsid=b_client_use_recording ") {
        let witness_db = target.database_id;
        let set_recording_permission = |value: u8| {
            format!(
            "clientaddperm cldbid={witness_db} permsid=b_client_use_recording permvalue={value} permskip=0"
        )
        };
        query(&mut control, &set_recording_permission(0)).await;
        let denied = witness
            .change_talk_power(
                TalkPowerChange::Recording { enabled: true },
                lobby,
                witness_initial.audio_generation,
            )
            .await;
        assert!(
            matches!(denied, Some(TalkPowerFailure::PermissionDenied { .. })),
            "{denied:?}"
        );
        query(&mut control, &set_recording_permission(1)).await;
    } else {
        println!("The fixture does not advertise a b_client_use_recording permission");
    }
    for enabled in [true, false] {
        let result = witness
            .change_talk_power(
                TalkPowerChange::Recording { enabled },
                lobby,
                witness_initial.audio_generation,
            )
            .await;
        assert_eq!(result, None);
        wait_for(&speaker, |s| {
            member(s, &witness_initial.identity_uid)
                .unwrap()
                .is_recording
                == enabled
        })
        .await;
        let info = query(
            &mut control,
            &format!("clientinfo clid={}", target.client_id),
        )
        .await;
        assert_eq!(id(&info, "client_is_recording="), u64::from(enabled));
    }
    println!("Recording status acknowledged and independently read back on start and stop");

    assert!(recipient
        .join_channel(remote_room, String::new())
        .await
        .is_none());
    wait_for(&recipient, |s| s.current_channel == Some(remote_room)).await;
    speaker
        .change_channel_subscription(remote_room, false, true, speaker_initial.audio_generation)
        .await;
    wait_for(&speaker, |s| {
        member(s, &recipient_initial.identity_uid).is_some()
    })
    .await;
    speaker.audio().set_devices(true, true, false, false);
    for session in [&recipient, &witness] {
        session.audio().set_devices(false, true, false, false);
    }
    wait_for(&speaker, |s| {
        member(s, &speaker_initial.identity_uid)
            .is_some_and(|me| me.microphone_enabled && me.output_enabled)
    })
    .await;
    for (channels, client_uids) in [
        (Vec::new(), vec![recipient_initial.identity_uid.clone()]),
        (vec![remote_room], Vec::new()),
    ] {
        let expected_channels = channels.clone();
        let expected_uids = client_uids.clone();
        let voice = speaker.audio();
        voice.set_channel_capture_suppressed(true);
        let unavailable_uid = "AAAAAAAAAAAAAAAAAAAAAAAAAAA=".to_owned();
        let token = voice.begin_group_whisper(WhisperTargets {
            channels,
            client_uids: client_uids.into_iter().chain([unavailable_uid]).collect(),
        });
        assert_ne!(token, 0);
        assert!(!voice.group_whisper_has_sent(token));
        let expected_before = recipient.audio().diagnostics().rx_packets;
        let wrong_before = witness.audio().diagnostics().rx_packets;
        assert!(send_pcm(&speaker, Some((token, 1))).await > 0);
        tokio::time::timeout(Duration::from_secs(2), async {
            while recipient.audio().diagnostics().rx_packets <= expected_before {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("whisper did not reach the target");
        assert_eq!(witness.audio().diagnostics().rx_packets, wrong_before);
        assert!(voice.group_whisper_has_sent(token));
        assert!(!voice.group_whisper_receipt(token, 1).complete);
        assert!(send_pcm(&speaker, Some((token, 2))).await > 0);
        let first = voice.group_whisper_receipt(token, 1);
        assert!(first.complete);
        assert_eq!(first.channels, expected_channels);
        assert_eq!(first.client_uids, expected_uids);
        voice.end_group_whisper(token);
        let second = voice.group_whisper_receipt(token, 2);
        assert!(second.complete);
        assert_eq!(second.channels, expected_channels);
        assert_eq!(second.client_uids, expected_uids);
        assert!(voice.group_whisper_has_sent(token));
    }
    let incoming = recipient.audio().take_talk_history(true);
    assert!(!incoming.is_empty());
    assert!(incoming.iter().all(|clip| {
        clip.sender == "WhisperQASpeaker"
            && clip.sender_uid == speaker_initial.identity_uid
            && !clip.not_played_live
            && !clip.pcm.is_empty()
    }));
    assert!(witness.audio().take_talk_history(true).is_empty());
    let voice = speaker.audio();
    voice.set_channel_capture_suppressed(true);
    let token = voice.begin_group_whisper(WhisperTargets {
        channels: vec![],
        client_uids: vec!["AAAAAAAAAAAAAAAAAAAAAAAAAAA=".into()],
    });
    assert_ne!(token, 0);
    // An unavailable member drops capture while ordinary channel audio is fenced.
    assert_eq!(send_pcm(&speaker, Some((token, 1))).await, 0);
    assert!(!voice.group_whisper_has_sent(token));
    let witness_before = witness.audio().diagnostics().rx_packets;
    let recipient_before = recipient.audio().diagnostics().rx_packets;
    voice.end_group_whisper(token);
    let no_targets = voice.group_whisper_receipt(token, 1);
    assert!(
        no_targets.complete && no_targets.channels.is_empty() && no_targets.client_uids.is_empty()
    );
    voice.set_channel_capture_suppressed(false);
    assert!(sent_frames(&speaker).await > 0);
    tokio::time::timeout(Duration::from_secs(2), async {
        while witness.audio().diagnostics().rx_packets <= witness_before {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("ordinary audio did not reach the sender's channel");
    assert_eq!(recipient.audio().diagnostics().rx_packets, recipient_before);
    println!("Member and channel whispers reached only the remote target; inactive target never fell back to ordinary speech");

    recipient
        .audio()
        .set_filtered_talk_senders(vec![speaker_initial.identity_uid.clone()]);
    voice.set_channel_capture_suppressed(true);
    let token = voice.begin_group_whisper(WhisperTargets {
        channels: vec![],
        client_uids: vec![recipient_initial.identity_uid.clone()],
    });
    assert_ne!(token, 0);
    let recipient_before = recipient.audio().diagnostics().rx_packets;
    assert!(sent_frames(&speaker).await > 0);
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert_eq!(recipient.audio().diagnostics().rx_packets, recipient_before);
    let filtered = recipient.audio().take_talk_history(true);
    assert!(!filtered.is_empty());
    assert!(filtered
        .iter()
        .all(|clip| clip.not_played_live && !clip.pcm.is_empty()));
    voice.end_group_whisper(token);
    voice.set_channel_capture_suppressed(false);

    assert!(recipient.join_channel(lobby, String::new()).await.is_none());
    wait_for(&recipient, |s| s.current_channel == Some(lobby)).await;
    assert!(sent_frames(&speaker).await > 0);
    tokio::time::timeout(Duration::from_secs(2), async {
        while recipient.audio().diagnostics().rx_packets <= recipient_before {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the talk sender filter dropped ordinary channel audio");
    println!("Filtered talks were archived without live playback; ordinary channel audio remained audible");

    for session in [&speaker, &recipient, &witness] {
        session.disconnect();
    }
}
