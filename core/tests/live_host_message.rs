use opents_core::{generate_identity, Session};
use std::time::Duration;

#[tokio::test]
#[ignore = "requires a disposable TS3 instance configured for the selected mode"]
async fn host_message_matches_server_mode() {
    let address = std::env::var("OPENTS_TEST_SERVER").expect("set disposable server address");
    let mode = std::env::var("OPENTS_TEST_HOST_MODE").expect("set expected host mode");
    let body = std::env::var("OPENTS_TEST_HOST_MESSAGE").expect("set expected host message");
    let session = Session::new(address, "Host Message Protocol QA".into(), generate_identity(), None);
    let snapshot = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let state = session.snapshot();
            if state.error.is_some() || state.current_channel.is_some() {
                break state;
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    })
    .await
    .expect("host message connection result");
    let modal = session.take_host_message(snapshot.audio_generation);
    let logged = session.take_chat().iter().any(|line| line.text == body);
    if mode == "quit" {
        let error = snapshot.error.expect("modalquit rejects the connection");
        eprintln!("{error}");
        assert!(error.starts_with("The server ended the connection with a host message."));
        assert!(error.contains(&body), "modalquit body absent");
    } else {
        assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
        assert_eq!(modal.as_deref(), (mode == "modal").then_some(body.as_str()));
        assert_eq!(logged, mode == "log");
        assert!(session.take_host_message(snapshot.audio_generation).is_none());
    }
    session.disconnect();
    assert!(session.wait_for_disconnect(2_500));
}
