// Run explicitly against a loopback fixture with a password-protected server and room.
use opents_core::{generate_identity, LoginOptions, Session, Snapshot};
use std::{env, net::SocketAddr, time::Duration};

async fn login(address: &str, options: LoginOptions) -> Snapshot {
    let session = Session::with_login_options(
        address.into(),
        "OpenTS Login QA".into(),
        generate_identity(),
        None,
        options,
    );
    let snapshot = tokio::time::timeout(Duration::from_secs(45), async {
        loop {
            let snapshot = session.snapshot();
            if snapshot.error.is_some() || snapshot.current_room.is_some() {
                break snapshot;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("login did not reach a terminal state");
    session.disconnect();
    // TS3 temporarily bans bursts of logins from the same source address.
    tokio::time::sleep(Duration::from_secs(3)).await;
    snapshot
}

#[tokio::test]
#[ignore = "requires a password-protected loopback TS3 fixture"]
async fn server_password_and_default_room() {
    let address = env::var("OPENTS_TEST_SERVER").unwrap();
    assert!(address.parse::<SocketAddr>().unwrap().ip().is_loopback());
    let server_password = env::var("OPENTS_TEST_SERVER_PASSWORD").unwrap();
    let room_password = env::var("OPENTS_TEST_ROOM_PASSWORD").unwrap();
    let default_room = env::var("OPENTS_TEST_ROOM_PATH").unwrap();
    let room_id = env::var("OPENTS_TEST_ROOM_ID").unwrap().parse().unwrap();

    let joined = login(
        &address,
        LoginOptions {
            server_password: server_password.clone(),
            default_room: default_room.clone(),
            room_password,
        },
    )
    .await;
    assert!(joined.error.is_none(), "login failed: {:?}", joined.error);
    assert_eq!(joined.current_room, Some(room_id));

    let lobby = login(
        &address,
        LoginOptions {
            server_password: server_password.clone(),
            ..LoginOptions::default()
        },
    )
    .await;
    assert!(lobby.error.is_none());
    assert!(lobby.current_room.is_some());
    assert_ne!(lobby.current_room, Some(room_id));

    let missing_room_password = login(
        &address,
        LoginOptions {
            server_password: server_password.clone(),
            default_room: default_room.clone(),
            ..LoginOptions::default()
        },
    )
    .await;
    assert_ne!(missing_room_password.current_room, Some(room_id));
    if let Some(error) = missing_room_password.error {
        assert_eq!(error, "Server refused connection: ChannelInvalidPassword");
    }

    let rejected = login(&address, LoginOptions::default()).await;
    assert_eq!(
        rejected.error.as_deref(),
        Some("Server refused connection: ServerInvalidPassword")
    );
    assert!(rejected.current_room.is_none());
}
