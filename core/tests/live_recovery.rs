// The fixture stops the virtual server after both clients have joined the protected room.
use opents_core::{generate_identity, Session};
use std::time::{Duration, Instant};

#[tokio::test]
#[ignore = "requires a disposable TS3 server and a coordinated restart"]
async fn return_to_last_room_after_extended_shutdown() {
    let address = std::env::var("OPENTS_TEST_SERVER").unwrap();
    let room = std::env::var("OPENTS_TEST_ROOM")
        .unwrap()
        .parse::<u64>()
        .unwrap();
    let name = std::env::var("OPENTS_TEST_NAME").unwrap();
    let session = Session::new(address, name.clone(), generate_identity(), None);
    let started = Instant::now();
    loop {
        let state = session.snapshot();
        assert!(state.error.is_none(), "{:?}", state.error);
        if state.current_room.is_some() {
            assert_ne!(state.current_room, Some(room));
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(20));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(session
        .join_room(room, "fixturepass".into())
        .await
        .is_none());
    let before = session.snapshot();
    assert_eq!(before.current_room, Some(room));
    eprintln!("{name} joined protected room {room}");
    let mut outage = None;
    loop {
        let state = session.snapshot();
        assert!(state.error.is_none(), "{:?}", state.error);
        if state.reconnecting {
            outage.get_or_insert_with(Instant::now);
            assert_eq!(state.audio_generation, before.audio_generation + 1);
        } else if let Some(start) = outage {
            if let Some(actual) = state.current_room {
                eprintln!("{name} recovered in {:?}, room {actual}", start.elapsed());
                assert!(start.elapsed() > Duration::from_secs(35));
                assert_eq!(state.server_key, before.server_key);
                assert_eq!(state.identity_uid, before.identity_uid);
                assert_eq!(actual, room);
                break;
            }
        }
        assert!(started.elapsed() < Duration::from_secs(130));
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    session.disconnect();
    assert!(session.wait_for_disconnect(2200));
}
