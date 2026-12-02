// Run explicitly against a disposable server with OPENTS_TEST_SERVER set.
use opents_core::{generate_identity, Session};
use std::time::{Duration, Instant};

async fn wait_for_members(observer: &Session, names: &[&str], present: bool) {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let snapshot = observer.snapshot();
            assert!(snapshot.error.is_none(), "{:?}", snapshot.error);
            if !snapshot.server.is_empty()
                && names.iter().all(|name| {
                    snapshot
                        .rooms
                        .iter()
                        .flat_map(|room| &room.member_details)
                        .any(|member| member.name == *name)
                        == present
                })
            {
                return;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("observer did not receive the expected roster");
}

#[tokio::test]
#[ignore = "requires a disposable TS3 instance"]
async fn disconnect_stops_two_sessions_and_the_observer_sees_both_depart() {
    let address = std::env::var("OPENTS_TEST_SERVER").expect("set the disposable server address");
    let connect =
        |name: &str| Session::new(address.clone(), name.into(), generate_identity(), None);
    let names = ["Apple Quit QA First", "Apple Quit QA Second"];
    let first = connect(names[0]);
    let second = connect(names[1]);
    let observer = connect("Apple Quit QA Observer");
    wait_for_members(&observer, &names, true).await;
    assert!(!first.wait_for_disconnect(1));
    assert!(!second.wait_for_disconnect(1));

    let started = Instant::now();
    first.disconnect();
    second.disconnect();
    assert!(first.wait_for_disconnect(2_200));
    assert!(second.wait_for_disconnect(2_200));
    wait_for_members(&observer, &names, false).await;
    eprintln!("both clients departed after {:?}", started.elapsed());
    assert!(started.elapsed() < Duration::from_secs(3));
    observer.disconnect();
    assert!(observer.wait_for_disconnect(2_200));
}
