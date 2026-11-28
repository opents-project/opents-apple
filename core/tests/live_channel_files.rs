use opents_core::{generate_identity, ChannelFileResult, Session, Snapshot};
use std::time::Duration;

async fn wait_for_snapshot(session: &Session, accepts: impl Fn(&Snapshot) -> bool) -> Snapshot {
    tokio::time::timeout(Duration::from_secs(40), async {
        loop {
            let snapshot = session.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if accepts(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("file test client did not reach the expected connection state")
}

async fn connect(address: String, name: &str) -> (std::sync::Arc<Session>, u64) {
    let session = Session::new(address, name.into(), generate_identity(), None);
    let snapshot = wait_for_snapshot(&session, |snapshot| snapshot.current_channel.is_some()).await;
    (session, snapshot.current_channel.unwrap())
}

fn success(result: ChannelFileResult) {
    assert_eq!(result.error, None);
}

fn denied(result: ChannelFileResult) {
    let error = result.error.expect("mutation unexpectedly allowed");
    assert!(error.to_lowercase().contains("permission"), "{error}");
    println!("DENIED {error}");
}

fn checkpoint(action: &str, channel: u64) {
    println!("CHECKPOINT {action} {channel}");
    let mut line = String::new();
    assert!(std::io::stdin().read_line(&mut line).unwrap() > 0);
}

#[tokio::test]
#[ignore = "requires a disposable TS3 instance and a ServerQuery driver"]
async fn permissions_and_server_state() {
    let address = std::env::var("OPENTS_FILE_TEST_SERVER").unwrap();
    let (owner, channel) = connect(address.clone(), "OpenTS-Files-Owner").await;
    checkpoint("grant", channel);
    check_download_resume(&owner, channel).await;
    checkpoint("probe-resume", channel);

    let (guest, guest_channel) = connect(address, "OpenTS-Files-Guest").await;
    assert_eq!(channel, guest_channel);
    let admin = owner.channel_file_job(channel, String::new());
    let guest_job = guest.channel_file_job(channel, String::new());
    let from = "OpenTS 文件 | QA";
    let to = "OpenTS 已改名 | QA";
    let from_path = format!("/{from}");
    let to_path = format!("/{to}");

    denied(guest_job.create_directory("/".into(), from.into()).await);
    checkpoint("create-denied", channel);
    success(admin.create_directory("/".into(), from.into()).await);
    checkpoint("created", channel);
    success(
        admin
            .create_directory(from_path.clone(), "Nested".into())
            .await,
    );
    checkpoint("nested", channel);
    success(
        admin
            .rename(format!("{from_path}/seed.txt"), "renamed.txt".into())
            .await,
    );
    checkpoint("file-renamed", channel);
    success(admin.delete(format!("{from_path}/renamed.txt")).await);
    checkpoint("file-deleted", channel);
    let listing = admin.list_files("/".into()).await;
    assert_eq!(listing.error, None);
    assert!(listing
        .entries
        .iter()
        .any(|row| row.name == from && row.directory));

    denied(guest_job.rename(from_path.clone(), to.into()).await);
    checkpoint("rename-denied", channel);
    success(admin.rename(from_path, to.into()).await);
    checkpoint("renamed", channel);
    let listing = admin.list_files("/".into()).await;
    assert_eq!(listing.error, None);
    assert!(listing
        .entries
        .iter()
        .any(|row| row.name == to && row.directory));
    assert!(!listing.entries.iter().any(|row| row.name == from));

    denied(guest_job.delete(to_path.clone()).await);
    checkpoint("delete-denied", channel);
    success(admin.delete(to_path).await);
    checkpoint("deleted", channel);
    let listing = admin.list_files("/".into()).await;
    assert_eq!(listing.error, None);
    assert!(!listing.entries.iter().any(|row| row.name == to));

    let generation = owner.snapshot().audio_generation;
    let recovery_name = "OpenTS recovery QA";
    let recovered_name = "OpenTS recovered QA";
    let recovery_path = format!("/{recovery_name}");
    let recovered_path = format!("/{recovered_name}");
    success(
        admin
            .create_directory("/".into(), recovery_name.into())
            .await,
    );
    checkpoint("before-restart", channel);
    checkpoint("restart", channel);
    wait_for_snapshot(&owner, |snapshot| snapshot.reconnecting).await;
    println!("RECONNECTING after virtual server restart");
    wait_for_snapshot(&owner, |snapshot| {
        snapshot.audio_generation > generation && snapshot.current_channel == Some(channel)
    })
    .await;
    assert_eq!(
        admin.delete(recovery_path.clone()).await.error.as_deref(),
        Some("Connection interrupted"),
    );
    let reconnected = owner.channel_file_job(channel, String::new());
    success(
        reconnected
            .rename(recovery_path, recovered_name.into())
            .await,
    );
    checkpoint("after-restart", channel);

    let generation = owner.snapshot().audio_generation;
    checkpoint("pause", channel);
    let interrupted_job = reconnected.clone();
    let interrupted_path = recovered_path.clone();
    let pending = tokio::spawn(async move { interrupted_job.delete(interrupted_path).await });
    wait_for_snapshot(&owner, |snapshot| snapshot.reconnecting).await;
    checkpoint("resume", channel);
    let pending_error = pending.await.unwrap().error;
    assert!(matches!(
        pending_error.as_deref(),
        Some("File request timed out" | "Connection interrupted")
    ));
    println!("IN-FLIGHT delete returned {pending_error:?}");
    wait_for_snapshot(&owner, |snapshot| {
        snapshot.audio_generation > generation && snapshot.current_channel == Some(channel)
    })
    .await;
    assert_eq!(
        reconnected
            .delete(recovered_path.clone())
            .await
            .error
            .as_deref(),
        Some("Connection interrupted"),
    );
    checkpoint("after-network-reconnect", channel);
    let reconnected = owner.channel_file_job(channel, String::new());
    success(reconnected.delete(recovered_path).await);
    checkpoint("after-network-loss", channel);

    owner.disconnect();
    guest.disconnect();
}

async fn check_download_resume(owner: &Session, channel: u64) {
    let folder = std::env::temp_dir().join(format!("opents-live-resume-{}", std::process::id()));
    std::fs::create_dir(&folder).unwrap();
    let source = folder.join("source");
    let bytes: Vec<u8> = (0..(2 * 1024 * 1024)).map(|i| (i % 251) as u8).collect();
    std::fs::write(&source, &bytes).unwrap();
    let remote = "/resume-qa.bin";
    success(
        owner
            .channel_file_job(channel, String::new())
            .upload(remote.into(), source.to_str().unwrap().into())
            .await,
    );
    for (action, name) in [
        ("tcp-only", "socket-retry"),
        ("resume-download", "resumed"),
        ("replace-download", "changed"),
    ] {
        let generation = owner.snapshot().audio_generation;
        let tcp_only = action == "tcp-only";
        checkpoint(
            if tcp_only {
                "arm-tcp-cut"
            } else {
                "arm-download-cut"
            },
            channel,
        );
        let destination = folder.join(name);
        let job = owner.channel_file_job(channel, String::new());
        let task = {
            let job = job.clone();
            let path = destination.to_str().unwrap().to_owned();
            tokio::spawn(async move { job.download(remote.into(), path).await })
        };
        let partial = 256 * 1024;
        if !tcp_only {
            tokio::time::timeout(Duration::from_secs(10), async {
                while job.transferred_fraction() != Some(0.125) {
                    assert!(!task.is_finished(), "download ended before the cut");
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await
            .expect("file relay did not reach the cut offset");
            // Trigger a control retransmission timeout even on an otherwise idle session.
            let control = owner.join_channel(channel, String::new());
            tokio::pin!(control);
            tokio::select! {
                _ = wait_for_snapshot(owner, |snapshot| snapshot.reconnecting) => {}
                _ = &mut control => {
                    wait_for_snapshot(owner, |snapshot| snapshot.reconnecting).await;
                }
            }
            assert_eq!(
                std::fs::metadata(&destination).unwrap().len(),
                partial as u64
            );
            assert_eq!(job.transferred_fraction(), Some(0.125));
            assert!(!task.is_finished());
            checkpoint(action, channel);
        }
        let result = tokio::time::timeout(Duration::from_secs(40), task)
            .await
            .unwrap()
            .unwrap();
        if action != "replace-download" {
            success(result);
            assert_eq!(owner.snapshot().audio_generation == generation, tcp_only);
            assert_eq!(std::fs::read(destination).unwrap(), bytes);
            assert_eq!(job.transferred_fraction(), Some(1.0));
        } else {
            assert_eq!(
                result.error.as_deref(),
                Some("Remote file changed during download")
            );
            assert_eq!(std::fs::read(destination).unwrap(), bytes[..partial]);
        }
        println!("VERIFIED {action}, interrupted after {partial} bytes");
    }
    std::fs::remove_dir_all(folder).unwrap();
}
